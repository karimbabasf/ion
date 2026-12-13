//! Arcium's Rescue cipher (CTR mode) and its Rescue-Prime key derivation over the curve25519 base
//! field, plaintext side only.
//!
//! Port of arcis-compiler 0.16.0 `src/utils/crypto/{rescue_cipher,rescue_desc,rescue_prime_hash,
//! key}.rs` and its TypeScript mirror in @arcium-hq/client 0.16.0 (`src/cryptography/`). The
//! vectors in `vectors/rescue_ts.json` come from that client.
//!
//! Shape: the cipher key is RescuePrimeHash([1, Z, 5]) where Z is the X25519 shared secret read as
//! a little-endian field element. Element j of a message uses counter block j / 5, which is the
//! Rescue permutation of [nonce, j / 5, 0, 0, 0], at offset j % 5; c = m + keystream (mod p).

use crypto_bigint::{impl_modulus, modular::constant_mod::Residue, Encoding, U256};
use sha3::{
    digest::{ExtendableOutput, Update, XofReader},
    Shake256,
};
use std::sync::OnceLock;

impl_modulus!(
    P25519,
    U256,
    "7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffed"
);

/// An element of GF(2^255 - 19).
pub type Fe = Residue<P25519, { U256::LIMBS }>;

/// Block size of the cipher (`RESCUE_KEY_COUNT` in arcis).
pub const BLOCK: usize = 5;
const HASH_WIDTH: usize = 12;
const HASH_RATE: usize = 7;
const HASH_CAPACITY: usize = 5;
/// Rounds from the reference formula (`get_n_rounds`): 10 for the m = 5 cipher, 8 for the
/// m = 12 hash. Pinned by the TS vectors; a wrong count changes every output.
const CIPHER_ROUNDS: usize = 10;
const HASH_ROUNDS: usize = 8;
/// alpha = 5, the smallest prime not dividing p - 1. alpha^-1 mod (p - 1):
const ALPHA_INV: U256 =
    U256::from_be_hex("4cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc1");
/// p as decimal, for the Rescue-XLIX seed string.
const P_DECIMAL: &str =
    "57896044618658097711785492504343953926634992332820282019728792003956564819949";

const fn fe_u64(x: u64) -> Fe {
    Fe::new(&U256::from_u64(x))
}

pub const ZERO: Fe = fe_u64(0);
pub const ONE: Fe = fe_u64(1);

/// A field element from a canonical 32-byte little-endian encoding. `None` when the value is not
/// below p: a ciphertext the chain holds is always canonical, so anything else is malformed.
pub fn fe_from_le32(bytes: &[u8; 32]) -> Option<Fe> {
    let v = U256::from_le_bytes(*bytes);
    if v >= P25519_MODULUS {
        return None;
    }
    Some(Fe::new(&v))
}

const P25519_MODULUS: U256 =
    U256::from_be_hex("7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffed");

pub fn fe_to_le32(x: &Fe) -> [u8; 32] {
    x.retrieve().to_le_bytes()
}

pub fn fe_from_u128(x: u128) -> Fe {
    Fe::new(&U256::from_u128(x))
}

/// The value as a u128, or `None` when it is 2^128 or more.
pub fn fe_to_u128(x: &Fe) -> Option<u128> {
    let bytes = fe_to_le32(x);
    if bytes[16..].iter().any(|&b| b != 0) {
        return None;
    }
    Some(u128::from_le_bytes(bytes[..16].try_into().unwrap()))
}

/// A 48-byte little-endian integer reduced mod p (how the reference samples round constants).
/// 2^256 = 38 (mod p).
fn fe_from_le48(bytes: &[u8]) -> Fe {
    let mut lo = [0u8; 32];
    lo.copy_from_slice(&bytes[..32]);
    let mut hi = [0u8; 32];
    hi[..16].copy_from_slice(&bytes[32..48]);
    Fe::new(&U256::from_le_bytes(lo)) + Fe::new(&U256::from_le_bytes(hi)) * fe_u64(38)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Cipher,
    Hash,
}

fn pow_alpha(x: &Fe) -> Fe {
    x.pow_bounded_exp(&U256::from_u64(5), 3)
}

fn pow_alpha_inv(x: &Fe) -> Fe {
    x.pow_bounded_exp(&ALPHA_INV, 255)
}

/// Cauchy MDS matrix: M[i][j] = 1 / (i + j) for i, j in 1..=m.
fn cauchy(m: usize) -> Vec<Vec<Fe>> {
    (1..=m)
        .map(|i| (1..=m).map(|j| fe_u64((i + j) as u64).invert().0).collect())
        .collect()
}

fn mat_vec(mat: &[Vec<Fe>], v: &[Fe]) -> Vec<Fe> {
    mat.iter()
        .map(|row| row.iter().zip(v).fold(ZERO, |acc, (a, b)| acc + *a * *b))
        .collect()
}

fn add(a: &[Fe], b: &[Fe]) -> Vec<Fe> {
    a.iter().zip(b).map(|(x, y)| *x + *y).collect()
}

/// Determinant by Gaussian elimination (only used for the reference's resample check).
fn det(mut a: Vec<Vec<Fe>>) -> Fe {
    let n = a.len();
    let mut d = ONE;
    for c in 0..n {
        let Some(p) = (c..n).find(|&r| a[r][c] != ZERO) else {
            return ZERO;
        };
        if p != c {
            a.swap(p, c);
            d = -d;
        }
        d *= a[c][c];
        let inv = a[c][c].invert().0;
        for r in c + 1..n {
            let f = a[r][c] * inv;
            for k in c..n {
                let t = a[c][k] * f;
                a[r][k] -= t;
            }
        }
    }
    d
}

/// All intermediate states of the Rescue permutation (the reference's `rescue_permutation`).
/// Cipher mode raises even rounds to alpha^-1 and odd rounds to alpha; hash mode the reverse.
fn permutation_states(mode: Mode, mds: &[Vec<Fe>], keys: &[Vec<Fe>], state: &[Fe]) -> Vec<Vec<Fe>> {
    let mut states = vec![add(state, &keys[0])];
    for r in 0..keys.len() - 1 {
        let even = r % 2 == 0;
        let inverse = (mode == Mode::Cipher) == even;
        let s: Vec<Fe> = states[r]
            .iter()
            .map(|x| if inverse { pow_alpha_inv(x) } else { pow_alpha(x) })
            .collect();
        states.push(add(&mat_vec(mds, &s), &keys[r + 1]));
    }
    states
}

fn permute(mode: Mode, mds: &[Vec<Fe>], keys: &[Vec<Fe>], state: &[Fe]) -> Vec<Fe> {
    permutation_states(mode, mds, keys, state).pop().unwrap()
}

struct Xof(Box<dyn XofReader + Send + Sync>);

impl Xof {
    fn new(seed: &[u8]) -> Self {
        let mut h = Shake256::default();
        h.update(seed);
        Xof(Box::new(h.finalize_xof()))
    }
    /// ceil(255 / 8) + 16 = 48 bytes per element, as the reference reads them.
    fn fe(&mut self) -> Fe {
        let mut buf = [0u8; 48];
        self.0.read(&mut buf);
        fe_from_le48(&buf)
    }
}

/// Cipher round constants: an invertible matrix M, an initial vector c0 and an affine term b,
/// then c_{r+1} = M c_r + b for 2 * rounds steps.
fn cipher_constants() -> &'static (Vec<Vec<Fe>>, Vec<Vec<Fe>>) {
    static C: OnceLock<(Vec<Vec<Fe>>, Vec<Vec<Fe>>)> = OnceLock::new();
    C.get_or_init(|| {
        let m = BLOCK;
        let mut xof = Xof::new(b"encrypt everything, compute anything");
        let mut mat: Vec<Vec<Fe>> = (0..m).map(|_| (0..m).map(|_| xof.fe()).collect()).collect();
        let init: Vec<Fe> = (0..m).map(|_| xof.fe()).collect();
        let affine: Vec<Fe> = (0..m).map(|_| xof.fe()).collect();
        while det(mat.clone()) == ZERO {
            mat = (0..m).map(|_| (0..m).map(|_| xof.fe()).collect()).collect();
        }
        let mut consts = vec![init];
        for r in 0..2 * CIPHER_ROUNDS {
            let next = add(&mat_vec(&mat, &consts[r]), &affine);
            consts.push(next);
        }
        (cauchy(m), consts)
    })
}

/// Hash round constants: a zero vector, then 2 * rounds vectors straight from SHAKE256.
fn hash_constants() -> &'static (Vec<Vec<Fe>>, Vec<Vec<Fe>>) {
    static C: OnceLock<(Vec<Vec<Fe>>, Vec<Vec<Fe>>)> = OnceLock::new();
    C.get_or_init(|| {
        let m = HASH_WIDTH;
        let seed = format!("Rescue-XLIX({P_DECIMAL},{m},{HASH_CAPACITY},256)");
        let mut xof = Xof::new(seed.as_bytes());
        let mut consts = vec![vec![ZERO; m]];
        for _ in 0..2 * HASH_ROUNDS {
            consts.push((0..m).map(|_| xof.fe()).collect());
        }
        (cauchy(m), consts)
    })
}

/// Rescue-Prime hash, rate 7, capacity 5, output truncated to 5 elements (the reference's
/// `RescuePrimeHash::digest`, padding of Algorithm 2).
pub fn rescue_prime_hash(message: &[Fe]) -> [Fe; BLOCK] {
    let (mds, consts) = hash_constants();
    let mut msg = message.to_vec();
    msg.push(ONE);
    while msg.len() % HASH_RATE != 0 {
        msg.push(ZERO);
    }
    let mut state = vec![ZERO; HASH_WIDTH];
    for chunk in msg.chunks(HASH_RATE) {
        for (s, x) in state.iter_mut().zip(chunk) {
            *s += *x;
        }
        state = permute(Mode::Hash, mds, consts, &state);
    }
    state[..BLOCK].try_into().unwrap()
}

/// The cipher for one shared secret. Holds the key schedule, so build it once per key.
pub struct RescueCipher {
    round_keys: Vec<Vec<Fe>>,
}

impl RescueCipher {
    /// From an X25519 shared secret: key = RescuePrimeHash([1, Z, 5]) (NIST SP 800-56C option 1,
    /// counter 1, FixedInfo = L = 5).
    pub fn from_shared_secret(shared: &[u8; 32]) -> Self {
        // Z is read without reduction checks, as both references do; an X25519 output is < p.
        let z = Fe::new(&U256::from_le_bytes(*shared));
        Self::from_key(rescue_prime_hash(&[ONE, z, fe_u64(BLOCK as u64)]))
    }

    pub fn from_key(key: [Fe; BLOCK]) -> Self {
        let (mds, consts) = cipher_constants();
        RescueCipher { round_keys: permutation_states(Mode::Cipher, mds, consts, &key) }
    }

    /// The first state of the key schedule minus c0 is the key itself; exposed for vectors.
    pub fn key(&self) -> [Fe; BLOCK] {
        let (_, consts) = cipher_constants();
        let k: Vec<Fe> = self.round_keys[0].iter().zip(&consts[0]).map(|(a, b)| *a - *b).collect();
        k.try_into().unwrap()
    }

    fn keystream_block(&self, nonce: u128, block: u64) -> Vec<Fe> {
        let (mds, _) = cipher_constants();
        let counter = [fe_from_u128(nonce), fe_u64(block), ZERO, ZERO, ZERO];
        permute(Mode::Cipher, mds, &self.round_keys, &counter)
    }

    /// Keystream for positions start..start + n.
    fn keystream(&self, nonce: u128, start: usize, n: usize) -> Vec<Fe> {
        let mut out = Vec::with_capacity(n);
        let mut cached: Option<(usize, Vec<Fe>)> = None;
        for pos in start..start + n {
            let block = pos / BLOCK;
            if cached.as_ref().map(|c| c.0) != Some(block) {
                cached = Some((block, self.keystream_block(nonce, block as u64)));
            }
            out.push(cached.as_ref().unwrap().1[pos % BLOCK]);
        }
        out
    }

    pub fn encrypt(&self, plaintext: &[Fe], nonce: u128) -> Vec<Fe> {
        self.keystream(nonce, 0, plaintext.len())
            .iter()
            .zip(plaintext)
            .map(|(k, m)| *m + *k)
            .collect()
    }

    pub fn decrypt(&self, ciphertext: &[Fe], nonce: u128) -> Vec<Fe> {
        self.decrypt_at(ciphertext, nonce, 0)
    }

    /// Decrypts elements that sat at positions start.. of a longer output, as a stop does after
    /// `reseal_all` (stop k holds positions 2k and 2k + 1 of a 10-element output).
    pub fn decrypt_at(&self, ciphertext: &[Fe], nonce: u128, start: usize) -> Vec<Fe> {
        self.keystream(nonce, start, ciphertext.len())
            .iter()
            .zip(ciphertext)
            .map(|(k, c)| *c - *k)
            .collect()
    }
}

/// Encrypts u128 values to an X25519 key the way a client does (`RescueCipher(x25519(priv, pub))`),
/// returning ciphertexts as 32-byte little-endian arrays.
pub fn encrypt_u128s(shared: &[u8; 32], values: &[u128], nonce: u128) -> Vec<[u8; 32]> {
    let pt: Vec<Fe> = values.iter().map(|v| fe_from_u128(*v)).collect();
    RescueCipher::from_shared_secret(shared)
        .encrypt(&pt, nonce)
        .iter()
        .map(fe_to_le32)
        .collect()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// Decimal string to a field element (test vectors use decimal).
    pub fn fe_dec(s: &str) -> Fe {
        let mut acc = U256::ZERO;
        for ch in s.bytes() {
            acc = acc.wrapping_mul(&U256::from_u64(10)).wrapping_add(&U256::from_u64((ch - b'0') as u64));
        }
        Fe::new(&acc)
    }

    #[test]
    fn alpha_inverse_inverts_alpha() {
        let x = fe_u64(123_456_789);
        assert_eq!(pow_alpha_inv(&pow_alpha(&x)), x);
        assert_eq!(pow_alpha(&pow_alpha_inv(&x)), x);
    }

    #[test]
    fn le48_reduction_matches_definition() {
        // 2^256 + 5 = 38 + 5 (mod p).
        let mut b = [0u8; 48];
        b[0] = 5;
        b[32] = 1;
        assert_eq!(fe_from_le48(&b), fe_u64(43));
    }

    #[test]
    fn decrypt_at_matches_a_slice_of_the_full_decryption() {
        let cipher = RescueCipher::from_key([fe_u64(1), fe_u64(2), fe_u64(3), fe_u64(4), fe_u64(5)]);
        let pt: Vec<Fe> = (0..10).map(|i| fe_u64(1000 + i)).collect();
        let ct = cipher.encrypt(&pt, 77);
        for k in 0..5 {
            let got = cipher.decrypt_at(&ct[2 * k..2 * k + 2], 77, 2 * k);
            assert_eq!(got, pt[2 * k..2 * k + 2].to_vec(), "stop {k}");
        }
    }

    #[test]
    fn non_canonical_ciphertext_is_rejected() {
        let mut p = P25519_MODULUS.to_le_bytes();
        assert!(fe_from_le32(&p).is_none());
        p[0] -= 1;
        assert!(fe_from_le32(&p).is_some());
    }
}

#[cfg(test)]
mod vectors {
    use super::tests::fe_dec;
    use super::*;
    use serde_json::Value;

    fn ts() -> Value {
        serde_json::from_str(include_str!("../vectors/rescue_ts.json")).unwrap()
    }

    fn h32(s: &str) -> [u8; 32] {
        hex::decode(s).unwrap().try_into().unwrap()
    }

    fn nonce(s: &str) -> u128 {
        u128::from_le_bytes(hex::decode(s).unwrap().try_into().unwrap())
    }

    /// TS encrypts, Rust decrypts and re-encrypts: every key, plaintext and ciphertext must match
    /// Arcium's client, including positions past the first 5-element block.
    #[test]
    fn rescue_matches_ts_client() {
        let v = ts();
        let mut ciphers = Vec::new();
        for k in v["kdf"].as_array().unwrap() {
            let secret = x25519_dalek::StaticSecret::from(h32(k["priv"].as_str().unwrap()));
            let peer = x25519_dalek::PublicKey::from(h32(k["peer_pub"].as_str().unwrap()));
            let shared = secret.diffie_hellman(&peer).to_bytes();
            assert_eq!(hex::encode(shared), k["shared"].as_str().unwrap(), "x25519");
            let cipher = RescueCipher::from_shared_secret(&shared);
            let want: Vec<Fe> = k["key"].as_array().unwrap().iter().map(|e| fe_dec(e.as_str().unwrap())).collect();
            assert_eq!(cipher.key().to_vec(), want, "Rescue-Prime key derivation");
            ciphers.push(cipher);
        }
        let mut n = 0;
        for c in v["cases"].as_array().unwrap() {
            let cipher = &ciphers[c["kdf"].as_u64().unwrap() as usize];
            let nonce = nonce(c["nonce"].as_str().unwrap());
            let pt: Vec<Fe> = c["plaintext"].as_array().unwrap().iter().map(|e| fe_dec(e.as_str().unwrap())).collect();
            let ct: Vec<Fe> = c["ciphertext"].as_array().unwrap().iter().map(|e| fe_from_le32(&h32(e.as_str().unwrap())).unwrap()).collect();
            assert_eq!(cipher.decrypt(&ct, nonce), pt, "decrypt case {n}");
            assert_eq!(cipher.encrypt(&pt, nonce), ct, "encrypt case {n}");
            for start in 0..ct.len() {
                assert_eq!(cipher.decrypt_at(&ct[start..], nonce, start), pt[start..].to_vec(), "decrypt_at {start} case {n}");
            }
            n += 1;
        }
        assert_eq!(n, 36);
        for h in v["hashes"].as_array().unwrap() {
            let msg: Vec<Fe> = h["message"].as_array().unwrap().iter().map(|e| fe_dec(e.as_str().unwrap())).collect();
            let want: Vec<Fe> = h["digest"].as_array().unwrap().iter().map(|e| fe_dec(e.as_str().unwrap())).collect();
            assert_eq!(rescue_prime_hash(&msg).to_vec(), want, "hash of {} elements", msg.len());
        }
    }

    /// Rust encrypts, Arcium's TS client decrypts (vectors/check.mjs). Needs `npm ci` in vectors/.
    #[test]
    fn ts_client_decrypts_rust_ciphertexts() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("vectors");
        assert!(
            dir.join("node_modules/@arcium-hq/client").exists(),
            "run `npm ci` in watcher/vectors first"
        );
        let mut cases = Vec::new();
        let mut seed = 0u8;
        let mut next = || {
            seed = seed.wrapping_add(1);
            let mut b = [0u8; 32];
            for (i, x) in b.iter_mut().enumerate() {
                *x = seed.wrapping_mul(31).wrapping_add(i as u8 * 7);
            }
            b
        };
        for len in [1usize, 2, 5, 6, 10, 12] {
            let secret = x25519_dalek::StaticSecret::from(next());
            let peer_secret = x25519_dalek::StaticSecret::from(next());
            let peer = x25519_dalek::PublicKey::from(&peer_secret);
            let shared = secret.diffie_hellman(&peer).to_bytes();
            let nonce_bytes: [u8; 16] = next()[..16].try_into().unwrap();
            let values: Vec<u128> = (0..len).map(|i| u128::MAX - (i as u128) * 0x1234_5678_9abc_def0).collect();
            let ct = encrypt_u128s(&shared, &values, u128::from_le_bytes(nonce_bytes));
            cases.push(serde_json::json!({
                "priv": hex::encode(secret.to_bytes()),
                "peer_pub": hex::encode(peer.as_bytes()),
                "nonce": hex::encode(nonce_bytes),
                "plaintext": values.iter().map(|v| v.to_string()).collect::<Vec<_>>(),
                "ciphertext": ct.iter().map(hex::encode).collect::<Vec<_>>(),
            }));
        }
        let path = std::env::temp_dir().join(format!("ion-watcher-rust-vectors-{}.json", std::process::id()));
        std::fs::write(&path, serde_json::to_string(&cases).unwrap()).unwrap();
        let out = std::process::Command::new("node")
            .arg(dir.join("check.mjs"))
            .arg(&path)
            .output()
            .expect("node on PATH");
        let _ = std::fs::remove_file(&path);
        assert!(
            out.status.success(),
            "TS client rejected Rust ciphertexts:\n{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
    }
}
