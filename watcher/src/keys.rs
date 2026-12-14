//! The seed, per-user trade keys, the store_secret offer and the encrypted trade_key request.

use chacha20poly1305::{aead::Aead, ChaCha20Poly1305, KeyInit, Nonce};
use hkdf::Hkdf;
use k256::ecdsa::SigningKey;
use rand_core::{OsRng, RngCore};
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroize;

use crate::rescue::{encrypt_u128s, fe_to_u128, RescueCipher};

/// The 32-byte seed every trade key derives from. Kept in the MXE (`store_secret`), sealed to
/// each new watcher (`seal_secret`), and otherwise only ever in this enclave's memory.
pub struct Seed([u8; 32]);

impl Drop for Seed {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

impl PartialEq for Seed {
    /// Without an early exit: whoever holds the admin key can have chosen seeds sealed to the
    /// watcher, and each one is compared against ours.
    fn eq(&self, other: &Self) -> bool {
        self.0.iter().zip(other.0.iter()).fold(0u8, |d, (a, b)| d | (a ^ b)) == 0
    }
}

impl Seed {
    pub fn random() -> Self {
        let mut b = [0u8; 32];
        OsRng.fill_bytes(&mut b);
        Seed(b)
    }

    /// Two u128 elements: e0 = little-endian bytes 0..16, e1 = bytes 16..32.
    pub fn to_elements(&self) -> [u128; 2] {
        [
            u128::from_le_bytes(self.0[..16].try_into().unwrap()),
            u128::from_le_bytes(self.0[16..].try_into().unwrap()),
        ]
    }

    pub fn from_elements(e: [u128; 2]) -> Self {
        let mut b = [0u8; 32];
        b[..16].copy_from_slice(&e[0].to_le_bytes());
        b[16..].copy_from_slice(&e[1].to_le_bytes());
        Seed(b)
    }

    #[cfg(any(test, feature = "local"))]
    pub fn from_bytes(b: [u8; 32]) -> Self {
        Seed(b)
    }

    /// HKDF-SHA256(ikm = seed, salt = "ion-watcher-v1", info = "hl-trade-key" || key_id_le8),
    /// with a counter byte appended to info in the (2^-128) case the output is 0 or >= n.
    pub fn trade_key(&self, key_id: u64) -> SigningKey {
        let hk = Hkdf::<Sha256>::new(Some(b"ion-watcher-v1"), &self.0);
        let mut info = b"hl-trade-key".to_vec();
        info.extend(key_id.to_le_bytes());
        for counter in 0u16..=256 {
            let mut i = info.clone();
            if counter > 0 {
                i.push((counter - 1) as u8);
            }
            let mut okm = [0u8; 32];
            hk.expand(&i, &mut okm).expect("32 bytes is a valid HKDF length");
            let key = SigningKey::from_slice(&okm);
            okm.zeroize();
            if let Ok(k) = key {
                return k;
            }
        }
        unreachable!("257 consecutive HKDF outputs outside the secp256k1 scalar range")
    }
}

pub const STORE_SECRET_LABEL: &[u8] = b"ion-store-secret-v1";

/// What `hello` carries when Secret is empty: the seed encrypted to the MXE for `store_secret`.
pub struct StoreSecretOffer {
    pub pubkey: [u8; 32],
    pub nonce: [u8; 16],
    pub cts: [[u8; 32]; 2],
}

impl StoreSecretOffer {
    /// Encrypts the seed's two elements to the MXE key with a one-time X25519 key and a random
    /// nonce, as a client encrypts an `Enc<Shared, [u128; 2]>` input. The nonce is a client nonce,
    /// so it stays below 2^64 (the program rejects others; program nonces start at 2^64): only the
    /// low 8 little-endian bytes are random.
    pub fn new(seed: &Seed, mxe_pub: &[u8; 32]) -> Self {
        let eph = StaticSecret::random_from_rng(OsRng);
        let pubkey = PublicKey::from(&eph).to_bytes();
        let shared = eph.diffie_hellman(&PublicKey::from(*mxe_pub)).to_bytes();
        let mut nonce = [0u8; 16];
        OsRng.fill_bytes(&mut nonce[..8]);
        let cts = encrypt_u128s(&shared, &seed.to_elements(), u128::from_le_bytes(nonce));
        StoreSecretOffer { pubkey, nonce, cts: [cts[0], cts[1]] }
    }

    /// What `attest` puts in user_data while this offer stands: SHA-256("ion-store-secret-v1" ||
    /// pubkey || nonce16 || ct0 || ct1). Whoever runs store_secret checks it against the exact bytes
    /// it submits, so the host that relays the hello cannot swap in a seed it picked.
    pub fn binding(&self) -> [u8; 32] {
        let mut h = Sha256::new();
        h.update(STORE_SECRET_LABEL);
        h.update(self.pubkey);
        h.update(self.nonce);
        h.update(self.cts[0]);
        h.update(self.cts[1]);
        h.finalize().into()
    }
}

/// Decrypts two sealed u128 elements that sat at output positions `index` and `index + 1`.
/// `None` if a ciphertext is not canonical or a plaintext is not a u128 (corrupt or not ours).
pub fn open_pair(cipher: &RescueCipher, cts: &[[u8; 32]; 2], nonce: u128, index: usize) -> Option<[u128; 2]> {
    let c = [crate::rescue::fe_from_le32(&cts[0])?, crate::rescue::fe_from_le32(&cts[1])?];
    let p = cipher.decrypt_at(&c, nonce, index);
    Some([fe_to_u128(&p[0])?, fe_to_u128(&p[1])?])
}

pub const TRADE_KEY_LABEL: &[u8] = b"ion-trade-key-v1";

#[derive(Debug, PartialEq)]
pub enum BoxError {
    LowOrderKey,
    Auth,
    Length,
}

/// X25519(client, watcher) of one trade_key request: only the phone and the enclave hold it.
pub struct RequestKey([u8; 32]);

impl Drop for RequestKey {
    fn drop(&mut self) {
        self.0.zeroize();
    }
}

impl RequestKey {
    /// What the attestation document's user_data commits to in a trade_key reply:
    /// HKDF-SHA256(ikm = X25519(client, watcher), salt = "ion-trade-key-v1",
    /// info = "user_data" || key_id_le8 || address20). Keyed, so the relayer, which sees the address
    /// and the document, has nothing to test key_id guesses against (a plain hash would give it an
    /// offline 2^64 search for a key_id, and with it orders on that user's account).
    pub fn user_data(&self, key_id: u64, address: &[u8; 20]) -> [u8; 32] {
        let mut info = b"user_data".to_vec();
        info.extend(key_id.to_le_bytes());
        info.extend(address);
        let mut out = [0u8; 32];
        Hkdf::<Sha256>::new(Some(TRADE_KEY_LABEL), &self.0)
            .expand(&info, &mut out)
            .expect("32 bytes is a valid HKDF length");
        out
    }
}

/// Opens a trade_key request: box = ChaCha20-Poly1305(HKDF-SHA256(X25519(client, watcher),
/// salt "ion-trade-key-v1"), key_id_le8 || challenge16). Returns (key_id, challenge, request key).
pub fn open_trade_key_request(
    watcher: &StaticSecret,
    client_pub: &[u8; 32],
    box_nonce: &[u8; 12],
    sealed: &[u8],
) -> Result<(u64, [u8; 16], RequestKey), BoxError> {
    let shared = watcher.diffie_hellman(&PublicKey::from(*client_pub));
    if !shared.was_contributory() {
        return Err(BoxError::LowOrderKey);
    }
    let key = box_key(shared.as_bytes());
    let mut plain = ChaCha20Poly1305::new((&key).into())
        .decrypt(Nonce::from_slice(box_nonce), sealed)
        .map_err(|_| BoxError::Auth)?;
    if plain.len() != 24 {
        plain.zeroize();
        return Err(BoxError::Length);
    }
    let key_id = u64::from_le_bytes(plain[..8].try_into().unwrap());
    let challenge: [u8; 16] = plain[8..].try_into().unwrap();
    plain.zeroize();
    Ok((key_id, challenge, RequestKey(shared.to_bytes())))
}

fn box_key(shared: &[u8; 32]) -> [u8; 32] {
    let mut k = [0u8; 32];
    Hkdf::<Sha256>::new(Some(TRADE_KEY_LABEL), shared)
        .expand(&[], &mut k)
        .expect("32 bytes is a valid HKDF length");
    k
}

/// Client side of the box, for tests and the Mac-side tools (the phone's code mirrors it). Returns
/// the box and the request key the client checks user_data with.
pub fn seal_trade_key_request(client: &StaticSecret, watcher_pub: &[u8; 32], box_nonce: &[u8; 12], key_id: u64, challenge: &[u8; 16]) -> (Vec<u8>, RequestKey) {
    let shared = client.diffie_hellman(&PublicKey::from(*watcher_pub));
    let key = box_key(shared.as_bytes());
    let mut plain = key_id.to_le_bytes().to_vec();
    plain.extend(challenge);
    let sealed = ChaCha20Poly1305::new((&key).into()).encrypt(Nonce::from_slice(box_nonce), plain.as_slice()).unwrap();
    (sealed, RequestKey(shared.to_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hl;

    #[test]
    fn seed_elements_round_trip() {
        let s = Seed::from_bytes(core::array::from_fn(|i| i as u8));
        assert_eq!(s.to_elements()[0], u128::from_le_bytes(core::array::from_fn(|i| i as u8)));
        assert!(Seed::from_elements(s.to_elements()) == s);
    }

    #[test]
    fn trade_keys_are_deterministic_and_distinct() {
        let s = Seed::from_bytes([7; 32]);
        let a = s.trade_key(1);
        assert_eq!(hl::address(&a), hl::address(&s.trade_key(1)));
        assert_ne!(hl::address(&a), hl::address(&s.trade_key(2)));
        assert_ne!(hl::address(&a), hl::address(&Seed::from_bytes([8; 32]).trade_key(1)));
    }

    #[test]
    fn trade_key_matches_rfc5869_construction() {
        // Recompute by hand: HMAC-based HKDF with the documented salt and info.
        let s = Seed::from_bytes([9; 32]);
        let mut okm = [0u8; 32];
        let mut info = b"hl-trade-key".to_vec();
        info.extend(42u64.to_le_bytes());
        Hkdf::<Sha256>::new(Some(b"ion-watcher-v1"), &[9; 32]).expand(&info, &mut okm).unwrap();
        assert_eq!(s.trade_key(42).to_bytes().as_slice(), okm.as_slice());
    }

    #[test]
    fn store_secret_offer_decrypts_with_the_mxe_side_key() {
        let mxe = StaticSecret::from([3u8; 32]);
        let mxe_pub = PublicKey::from(&mxe).to_bytes();
        let seed = Seed::random();
        let offer = StoreSecretOffer::new(&seed, &mxe_pub);
        // A client nonce: the program rejects store_secret with a nonce at or above 2^64.
        assert_eq!(offer.nonce[8..], [0u8; 8]);
        assert!(u128::from_le_bytes(offer.nonce) < 1 << 64);
        assert_ne!(offer.nonce[..8], [0u8; 8], "low half random");
        // The MXE computes the same shared secret from its private key and the offer's pubkey.
        let shared = mxe.diffie_hellman(&PublicKey::from(offer.pubkey)).to_bytes();
        let cipher = RescueCipher::from_shared_secret(&shared);
        let got = open_pair(&cipher, &offer.cts, u128::from_le_bytes(offer.nonce), 0).unwrap();
        assert!(Seed::from_elements(got) == seed);
    }

    /// The vector verify/attestation.ts checks its storeSecretBinding against (fixed offer bytes;
    /// the values are in verify/fixtures/store-secret-vector.json).
    #[test]
    fn store_secret_binding_vector() {
        let offer = StoreSecretOffer { pubkey: [0x11; 32], nonce: [0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0, 0, 0, 0, 0, 0, 0, 0], cts: [[0x33; 32], [0x44; 32]] };
        let got = serde_json::json!({
            "pubkey": hex::encode(offer.pubkey),
            "nonce": hex::encode(offer.nonce),
            "cts": [hex::encode(offer.cts[0]), hex::encode(offer.cts[1])],
            "binding": hex::encode(offer.binding()),
        });
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/verify/fixtures/store-secret-vector.json");
        let want: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap_or_default()).unwrap_or_default();
        assert_eq!(got, want, "regenerate {path} with:\n{}", serde_json::to_string_pretty(&got).unwrap());
        // Every field is bound: one flipped bit anywhere gives another binding.
        for field in 0..4 {
            let mut o = StoreSecretOffer { pubkey: offer.pubkey, nonce: offer.nonce, cts: offer.cts };
            match field {
                0 => o.pubkey[31] ^= 1,
                1 => o.nonce[0] ^= 1,
                2 => o.cts[0][0] ^= 1,
                _ => o.cts[1][31] ^= 1,
            }
            assert_ne!(o.binding(), offer.binding(), "field {field}");
        }
    }

    /// The vector verify/trade-key.ts checks its own box against (both sides must agree byte for
    /// byte). Fixed keys; the values are in verify/fixtures/trade-key-vector.json.
    #[test]
    fn trade_key_box_vector() {
        let watcher = StaticSecret::from([0x21u8; 32]);
        let client = StaticSecret::from([0x34u8; 32]);
        let wpub = PublicKey::from(&watcher).to_bytes();
        let (nonce, challenge, key_id) = ([0x56u8; 12], [0x78u8; 16], 0x0123_4567_89ab_cdefu64);
        let (sealed, client_key) = seal_trade_key_request(&client, &wpub, &nonce, key_id, &challenge);
        let address = hl::address(&Seed::from_bytes([0x9a; 32]).trade_key(key_id));
        let got = serde_json::json!({
            "watcher_pub": hex::encode(wpub),
            "client_priv": hex::encode(client.to_bytes()),
            "client_pub": hex::encode(PublicKey::from(&client).to_bytes()),
            "box_nonce": hex::encode(nonce),
            "challenge": hex::encode(challenge),
            "key_id": key_id.to_string(),
            "box": hex::encode(&sealed),
            "address": hl::address_hex(&address),
            "user_data": hex::encode(client_key.user_data(key_id, &address)),
        });
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/verify/fixtures/trade-key-vector.json");
        let want: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap_or_default()).unwrap_or_default();
        assert_eq!(got, want, "regenerate {path} with:\n{}", serde_json::to_string_pretty(&got).unwrap());
        let (k, c, watcher_key) = open_trade_key_request(&watcher, &PublicKey::from(&client).to_bytes(), &nonce, &sealed).unwrap();
        assert_eq!((k, c), (key_id, challenge));
        assert_eq!(watcher_key.user_data(key_id, &address), client_key.user_data(key_id, &address));
        // Bound to this request's secret: another client's key gives another value.
        let (_, other) = seal_trade_key_request(&StaticSecret::from([0x35u8; 32]), &wpub, &nonce, key_id, &challenge);
        assert_ne!(other.user_data(key_id, &address), client_key.user_data(key_id, &address));
    }

    #[test]
    fn trade_key_box_round_trip_and_tamper() {
        let watcher = StaticSecret::from([5u8; 32]);
        let wpub = PublicKey::from(&watcher).to_bytes();
        let client = StaticSecret::from([6u8; 32]);
        let cpub = PublicKey::from(&client).to_bytes();
        let n = [1u8; 12];
        let ch = [2u8; 16];
        let (mut b, _) = seal_trade_key_request(&client, &wpub, &n, 0xdead_beef_0123, &ch);
        let (k, c, _) = open_trade_key_request(&watcher, &cpub, &n, &b).unwrap();
        assert_eq!((k, c), (0xdead_beef_0123, ch));
        b[3] ^= 1;
        assert_eq!(open_trade_key_request(&watcher, &cpub, &n, &b).err(), Some(BoxError::Auth));
        // The all-zero point gives a non-contributory shared secret.
        assert_eq!(open_trade_key_request(&watcher, &[0u8; 32], &n, &b).err(), Some(BoxError::LowOrderKey));
    }
}
