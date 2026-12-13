//! The watcher's state machine, free of I/O: chain updates and marks go in, signed orders come out.
//! Everything that decides whether a stop is armed or fired lives here and is unit tested.

use std::collections::{HashMap, HashSet};

use k256::ecdsa::SigningKey;
use x25519_dalek::{PublicKey, StaticSecret};

use crate::accounts::{ConfigAccount, SecretAccount, StopAccount, SECRET_EMPTY, SECRET_STORED, STOP_LIVE};
use crate::hl;
use crate::keys::{open_pair, Seed, StoreSecretOffer};
use crate::rescue::RescueCipher;

/// Limit price distance from the mark for a fire (docs/g2-design.md: mark -/+ 5%).
pub const SLIPPAGE_BPS: u64 = 500;

/// A stop as the phone encrypted it (StopData minus cancel_key, which only the MXE sees).
#[derive(Clone, Debug, PartialEq)]
pub struct StopPlain {
    pub key_id: u64,
    pub coin: u8,
    pub is_buy: bool,
    pub above: bool,
    pub reduce_only: bool,
    pub trigger: u64,
    pub size: u64,
}

impl StopPlain {
    /// e0 = trigger + size * 2^64; e1 = key_id + coin * 2^64 + is_buy * 2^72 + above * 2^73 +
    /// reduce_only * 2^74. Any other bit set means the elements are not a sealed stop.
    pub fn unpack(e: [u128; 2]) -> Option<Self> {
        if e[1] >> 75 != 0 {
            return None;
        }
        Some(StopPlain {
            trigger: e[0] as u64,
            size: (e[0] >> 64) as u64,
            key_id: e[1] as u64,
            coin: (e[1] >> 64) as u8,
            is_buy: (e[1] >> 72) & 1 == 1,
            above: (e[1] >> 73) & 1 == 1,
            reduce_only: (e[1] >> 74) & 1 == 1,
        })
    }

    pub fn pack(&self) -> [u128; 2] {
        [
            self.trigger as u128 | (self.size as u128) << 64,
            self.key_id as u128
                | (self.coin as u128) << 64
                | (self.is_buy as u128) << 72
                | (self.above as u128) << 73
                | (self.reduce_only as u128) << 74,
        ]
    }

    pub fn crossed(&self, mark_e8: u64) -> bool {
        if self.above {
            mark_e8 >= self.trigger
        } else {
            mark_e8 <= self.trigger
        }
    }
}

pub enum SeedState {
    /// Secret not read yet.
    Unknown,
    /// Secret was empty: this seed is offered for store_secret.
    Offered(Seed, StoreSecretOffer),
    /// Secret is pending or stored; waiting for it to be sealed to this watcher's epoch. Holds our
    /// own seed when we offered it, to check the round trip.
    Awaiting(Option<Seed>),
    Ready(Seed),
    /// The sealed seed is not the one this watcher offered, or did not decrypt. No trade keys.
    Mismatch,
}

struct Tracked {
    id: [u8; 16],
    epoch: u32,
    sealed: (u128, u8, [[u8; 32]; 2]),
    plain: StopPlain,
    signer: Option<SigningKey>,
}

/// One fire: the signed body to POST, or the reason no order could be built.
pub struct Fire {
    pub id: [u8; 16],
    pub body: Result<String, &'static str>,
}

pub struct Core {
    x25519: StaticSecret,
    pub x25519_pub: [u8; 32],
    mxe_pub: [u8; 32],
    cipher: RescueCipher,
    config: Option<ConfigAccount>,
    secret: Option<SecretAccount>,
    seed: SeedState,
    stops: HashMap<[u8; 32], Tracked>,
    fired: HashSet<[u8; 16]>,
    sz_decimals: HashMap<String, u32>,
    last_nonce: u64,
}

impl Core {
    pub fn new(x25519: StaticSecret, mxe_pub: [u8; 32]) -> Self {
        let x25519_pub = PublicKey::from(&x25519).to_bytes();
        let shared = x25519.diffie_hellman(&PublicKey::from(mxe_pub)).to_bytes();
        Core {
            cipher: RescueCipher::from_shared_secret(&shared),
            x25519,
            x25519_pub,
            mxe_pub,
            config: None,
            secret: None,
            seed: SeedState::Unknown,
            stops: HashMap::new(),
            fired: HashSet::new(),
            sz_decimals: HashMap::new(),
            last_nonce: 0,
        }
    }

    pub fn x25519_secret(&self) -> &StaticSecret {
        &self.x25519
    }

    /// This watcher's epoch: Config.watcher_epoch while Config names this watcher's key.
    pub fn my_epoch(&self) -> Option<u32> {
        self.config.as_ref().filter(|c| c.watcher_x25519 == self.x25519_pub).map(|c| c.watcher_epoch)
    }

    pub fn coins(&self) -> Vec<String> {
        self.config.as_ref().map(|c| c.coins.iter().map(|k| k.name.clone()).collect()).unwrap_or_default()
    }

    pub fn secret_state(&self) -> &'static str {
        match self.seed {
            SeedState::Unknown => "unknown",
            SeedState::Offered(..) => "offered",
            SeedState::Awaiting(_) => "awaiting_seal",
            SeedState::Ready(_) => "ready",
            SeedState::Mismatch => "mismatch",
        }
    }

    pub fn offer(&self) -> Option<&StoreSecretOffer> {
        match &self.seed {
            SeedState::Offered(_, o) => Some(o),
            _ => None,
        }
    }

    pub fn seed(&self) -> Option<&Seed> {
        match &self.seed {
            SeedState::Ready(s) => Some(s),
            _ => None,
        }
    }

    /// Stops that would fire on a crossing mark right now (decrypted, with a trade key).
    pub fn armed(&self) -> usize {
        self.stops.values().filter(|t| t.signer.is_some()).count()
    }

    pub fn set_sz_decimals(&mut self, m: HashMap<String, u32>) {
        self.sz_decimals = m;
    }

    pub fn on_config(&mut self, c: ConfigAccount) {
        let before = self.my_epoch();
        self.config = Some(c);
        if self.my_epoch() != before {
            // Stops sealed to another epoch are no longer ours; resealed ones arrive as updates.
            let epoch = self.my_epoch();
            self.stops.retain(|_, t| Some(t.epoch) == epoch);
        }
        self.advance_seed();
    }

    pub fn on_secret(&mut self, s: SecretAccount) {
        self.secret = Some(s);
        self.advance_seed();
    }

    fn advance_seed(&mut self) {
        let Some(sec) = self.secret.clone() else { return };
        loop {
            let next = match std::mem::replace(&mut self.seed, SeedState::Unknown) {
                SeedState::Unknown if sec.status == SECRET_EMPTY => {
                    let seed = Seed::random();
                    let offer = StoreSecretOffer::new(&seed, &self.mxe_pub);
                    SeedState::Offered(seed, offer)
                }
                SeedState::Unknown => SeedState::Awaiting(None),
                SeedState::Offered(seed, offer) if sec.status == SECRET_EMPTY => {
                    self.seed = SeedState::Offered(seed, offer);
                    return;
                }
                SeedState::Offered(seed, _) => SeedState::Awaiting(Some(seed)),
                SeedState::Awaiting(ours) => {
                    let sealed_to_me = sec.status == SECRET_STORED && self.my_epoch() == Some(sec.sealed_epoch);
                    if !sealed_to_me {
                        self.seed = SeedState::Awaiting(ours);
                        return;
                    }
                    match open_pair(&self.cipher, &sec.sealed, sec.sealed_nonce, 0).map(Seed::from_elements) {
                        Some(got) => match ours {
                            Some(mine) if mine != got => SeedState::Mismatch,
                            _ => SeedState::Ready(got),
                        },
                        None => SeedState::Mismatch,
                    }
                }
                done => {
                    self.seed = done;
                    if let SeedState::Ready(_) = self.seed {
                        self.derive_signers();
                    }
                    return;
                }
            };
            self.seed = next;
        }
    }

    fn derive_signers(&mut self) {
        if let SeedState::Ready(seed) = &self.seed {
            for t in self.stops.values_mut().filter(|t| t.signer.is_none()) {
                t.signer = Some(seed.trade_key(t.plain.key_id));
            }
        }
    }

    /// A Stop account changed (or closed, `None`). Returns why it was not armed, for logs that
    /// never carry stop contents.
    pub fn on_stop(&mut self, addr: [u8; 32], acct: Option<StopAccount>) -> Option<&'static str> {
        let Some(a) = acct else {
            self.stops.remove(&addr);
            return Some("closed");
        };
        if a.status != STOP_LIVE {
            self.stops.remove(&addr);
            return Some("not live");
        }
        if self.my_epoch().is_none() || self.my_epoch() != Some(a.sealed_epoch) {
            self.stops.remove(&addr);
            return Some("sealed to another epoch");
        }
        if self.fired.contains(&a.id) {
            self.stops.remove(&addr);
            return Some("already fired");
        }
        let sealed = (a.sealed_nonce, a.sealed_index, a.sealed);
        if self.stops.get(&addr).is_some_and(|t| t.sealed == sealed && t.id == a.id) {
            return None;
        }
        let n_coins = self.config.as_ref().map_or(0, |c| c.coins.len());
        let plain = open_pair(&self.cipher, &a.sealed, a.sealed_nonce, a.sealed_index as usize)
            .and_then(StopPlain::unpack)
            .filter(|p| (p.coin as usize) < n_coins && p.size > 0 && p.trigger > 0);
        let Some(plain) = plain else {
            self.stops.remove(&addr);
            return Some("sealed data invalid");
        };
        let signer = self.seed().map(|s| s.trade_key(plain.key_id));
        self.stops.insert(addr, Tracked { id: a.id, epoch: a.sealed_epoch, sealed, plain, signer });
        None
    }

    /// A full getProgramAccounts sweep: anything tracked but absent was closed.
    pub fn on_snapshot(&mut self, all: Vec<([u8; 32], StopAccount)>) {
        let present: HashSet<[u8; 32]> = all.iter().map(|(a, _)| *a).collect();
        self.stops.retain(|a, _| present.contains(a));
        for (addr, acct) in all {
            self.on_stop(addr, Some(acct));
        }
    }

    /// A mark for `coin`. Every armed stop it crosses fires once, here and now.
    pub fn on_mark(&mut self, coin: &str, mark_e8: u64, now_ms: u64) -> Vec<Fire> {
        let Some(cfg) = &self.config else { return vec![] };
        let Some(idx) = cfg.coins.iter().position(|c| c.name == coin) else { return vec![] };
        let asset = cfg.coins[idx].hl_asset;
        let hits: Vec<[u8; 32]> = self
            .stops
            .iter()
            .filter(|(_, t)| t.signer.is_some() && t.plain.coin as usize == idx && t.plain.crossed(mark_e8))
            .map(|(a, _)| *a)
            .collect();
        let szd = self.sz_decimals.get(coin).copied();
        let mut out = Vec::new();
        for addr in hits {
            let t = self.stops.remove(&addr).unwrap();
            self.fired.insert(t.id);
            let body = (|| {
                let szd = szd.ok_or("no_meta")?;
                let sz_e8 = hl::floor_size(t.plain.size, szd).ok_or("size_rounds_to_zero")?;
                let px_e8 = hl::fire_limit(mark_e8, t.plain.is_buy, SLIPPAGE_BPS, szd);
                let order = hl::Order { asset, is_buy: t.plain.is_buy, px_e8, sz_e8, reduce_only: t.plain.reduce_only };
                let action = hl::order_action(&order);
                self.last_nonce = now_ms.max(self.last_nonce + 1);
                let sig = hl::sign_l1(t.signer.as_ref().unwrap(), &action, self.last_nonce);
                Ok(hl::exchange_body(&action, self.last_nonce, &sig))
            })();
            out.push(Fire { id: t.id, body });
        }
        out
    }

    /// The agent address for a key_id (trade_key requests). `None` until the seed is ready.
    pub fn trade_key_address(&self, key_id: u64) -> Option<[u8; 20]> {
        self.seed().map(|s| hl::address(&s.trade_key(key_id)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::{build, parse_config, parse_secret, parse_stop, SECRET_STORED};
    use crate::rescue::encrypt_u128s;

    struct Mxe {
        secret: StaticSecret,
        public: [u8; 32],
    }

    impl Mxe {
        fn new() -> Self {
            let secret = StaticSecret::from([0x42; 32]);
            let public = PublicKey::from(&secret).to_bytes();
            Mxe { secret, public }
        }
        /// What seal_to_watcher or reseal_all writes: values sealed to the watcher's key.
        fn seal(&self, watcher: &[u8; 32], values: &[u128], nonce: u128) -> Vec<[u8; 32]> {
            let shared = self.secret.diffie_hellman(&PublicKey::from(*watcher)).to_bytes();
            encrypt_u128s(&shared, values, nonce)
        }
    }

    fn btc_stop() -> StopPlain {
        StopPlain { key_id: 77, coin: 0, is_buy: false, above: false, reduce_only: true, trigger: 90_000 * 100_000_000, size: 123_456 }
    }

    fn setup() -> (Core, Mxe) {
        let mxe = Mxe::new();
        let mut core = Core::new(StaticSecret::from([0x11; 32]), mxe.public);
        core.set_sz_decimals([("BTC".to_string(), 5), ("ETH".to_string(), 4)].into());
        let me = core.x25519_pub;
        core.on_config(parse_config(&build::config(me, 3, &[("BTC", 3), ("ETH", 4)])).unwrap());
        (core, mxe)
    }

    /// Runs the seed to Ready through the real flow: offer, store, seal to epoch 3.
    fn ready(core: &mut Core, mxe: &Mxe) {
        core.on_secret(parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap());
        let offer = core.offer().unwrap();
        let shared = mxe.secret.diffie_hellman(&PublicKey::from(offer.pubkey)).to_bytes();
        let seed = open_pair(&RescueCipher::from_shared_secret(&shared), &offer.cts, u128::from_le_bytes(offer.nonce), 0).unwrap();
        let sealed = mxe.seal(&core.x25519_pub, &seed, 1001);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 1001, [sealed[0], sealed[1]])).unwrap());
        assert_eq!(core.secret_state(), "ready");
    }

    fn stop_account(core: &Core, mxe: &Mxe, id: u8, plain: &StopPlain, nonce: u128, index: usize) -> StopAccount {
        // reseal_all layout: the stop's two elements sit at `index` of a longer output.
        let mut values = vec![0u128; index];
        values.extend(plain.pack());
        let cts = mxe.seal(&core.x25519_pub, &values, nonce);
        parse_stop(&build::stop([id; 16], STOP_LIVE, 3, nonce, index as u8, [cts[index], cts[index + 1]])).unwrap()
    }

    #[test]
    fn pack_round_trip_and_extra_bits_rejected() {
        let p = btc_stop();
        assert_eq!(StopPlain::unpack(p.pack()), Some(p.clone()));
        let mut e = p.pack();
        e[1] |= 1 << 75;
        assert!(StopPlain::unpack(e).is_none());
    }

    #[test]
    fn seed_flow_first_boot_round_trip() {
        let (mut core, mxe) = setup();
        assert_eq!(core.secret_state(), "unknown");
        ready(&mut core, &mxe);
        assert!(core.trade_key_address(77).is_some());
    }

    #[test]
    fn seed_flow_rejects_a_different_seed() {
        let (mut core, mxe) = setup();
        core.on_secret(parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap());
        assert_eq!(core.secret_state(), "offered");
        // Someone else's seed lands in the MXE and is sealed to us.
        let sealed = mxe.seal(&core.x25519_pub, &[1, 2], 5);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 5, [sealed[0], sealed[1]])).unwrap());
        assert_eq!(core.secret_state(), "mismatch");
        assert!(core.trade_key_address(1).is_none());
    }

    #[test]
    fn seed_flow_later_boot_accepts_stored_seed_sealed_to_my_epoch() {
        let (mut core, mxe) = setup();
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 2, 0, [[0; 32]; 2])).unwrap());
        assert_eq!(core.secret_state(), "awaiting_seal");
        let sealed = mxe.seal(&core.x25519_pub, &[9, 10], 6);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 6, [sealed[0], sealed[1]])).unwrap());
        assert_eq!(core.secret_state(), "ready");
        assert!(core.seed().unwrap() == &Seed::from_elements([9, 10]));
    }

    #[test]
    fn arms_fires_once_and_signs_with_the_derived_key() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        // Index 4 of a 10-element reseal output: positions 4 and 5 straddle two counter blocks.
        let acct = stop_account(&core, &mxe, 1, &btc_stop(), 555, 4);
        assert_eq!(core.on_stop([1; 32], Some(acct.clone())), None);
        assert_eq!(core.armed(), 1);
        assert!(core.on_mark("BTC", 90_001 * 100_000_000, 1).is_empty(), "above the trigger");
        assert!(core.on_mark("ETH", 1, 2).is_empty(), "other coin");
        let fires = core.on_mark("BTC", 89_999 * 100_000_000, 1_700_000_000_000);
        assert_eq!(fires.len(), 1);
        let body = fires[0].body.as_ref().unwrap();
        // Sell IOC at mark - 5%, rounded up to 5 significant figures; size floored to 5 decimals.
        assert!(body.contains(r#""b":false,"p":"85500","s":"0.00123","r":true"#), "{body}");
        assert!(body.contains(r#""nonce":1700000000000"#));
        // The signature recovers to the trade key the seed derives for key_id 77.
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let action = crate::hl::order_action(&crate::hl::Order { asset: 3, is_buy: false, px_e8: 85_500 * 100_000_000, sz_e8: 123_000, reduce_only: true });
        let digest = crate::hl::l1_digest(&action, 1_700_000_000_000, "b", None);
        let sig = k256::ecdsa::Signature::from_slice(&[hex::decode(&v["signature"]["r"].as_str().unwrap()[2..]).unwrap(), hex::decode(&v["signature"]["s"].as_str().unwrap()[2..]).unwrap()].concat()).unwrap();
        let recid = k256::ecdsa::RecoveryId::from_byte(v["signature"]["v"].as_u64().unwrap() as u8 - 27).unwrap();
        let vk = k256::ecdsa::VerifyingKey::recover_from_prehash(&digest, &sig, recid).unwrap();
        assert_eq!(vk, *core.seed().unwrap().trade_key(77).verifying_key());
        // Never twice, even if the chain still shows it live.
        assert!(core.on_mark("BTC", 1, 3).is_empty());
        core.on_stop([1; 32], Some(acct));
        assert_eq!(core.armed(), 0);
    }

    #[test]
    fn stops_wait_for_the_seed_and_drop_on_close_epoch_or_status() {
        let (mut core, mxe) = setup();
        let acct = stop_account(&core, &mxe, 2, &btc_stop(), 7, 0);
        core.on_stop([2; 32], Some(acct.clone()));
        assert_eq!(core.armed(), 0, "no seed yet");
        assert!(core.on_mark("BTC", 1, 1).is_empty());
        ready(&mut core, &mxe);
        assert_eq!(core.armed(), 1, "signer derived once the seed is ready");
        core.on_snapshot(vec![]);
        assert_eq!(core.armed(), 0, "closed: missing from the sweep");
        core.on_stop([2; 32], Some(acct.clone()));
        let mut fired = acct.clone();
        fired.status = 2;
        core.on_stop([2; 32], Some(fired));
        assert_eq!(core.armed(), 0, "status no longer live");
        let mut other = acct.clone();
        other.sealed_epoch = 2;
        assert_eq!(core.on_stop([2; 32], Some(other)), Some("sealed to another epoch"));
        core.on_stop([2; 32], Some(acct));
        assert_eq!(core.armed(), 1);
        let me = core.x25519_pub;
        let mut not_me = me;
        not_me[0] ^= 1;
        core.on_config(parse_config(&build::config(not_me, 4, &[("BTC", 3)])).unwrap());
        assert_eq!(core.armed(), 0, "another watcher was set: drop everything");
    }

    #[test]
    fn corrupt_sealed_data_is_not_armed() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        let good = stop_account(&core, &mxe, 3, &btc_stop(), 8, 0);
        let mut acct = good.clone();
        acct.sealed[1][20] ^= 1;
        assert_eq!(core.on_stop([3; 32], Some(acct)), Some("sealed data invalid"));
        // Rescue CTR is additive: a low-bit change shifts the plaintext and still decrypts to a
        // well-formed stop. Integrity therefore comes from reading the chain over verified TLS,
        // never from the relayer.
        let mut shifted = good;
        shifted.sealed[1][0] ^= 1;
        assert_eq!(core.on_stop([3; 32], Some(shifted)), None);
        let bad_coin = StopPlain { coin: 3, ..btc_stop() };
        let acct = stop_account(&core, &mxe, 4, &bad_coin, 9, 0);
        assert_eq!(core.on_stop([4; 32], Some(acct)), Some("sealed data invalid"));
    }

    #[test]
    fn tiny_size_fires_once_with_an_error() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        let tiny = StopPlain { size: 999, ..btc_stop() };
        core.on_stop([5; 32], Some(stop_account(&core, &mxe, 5, &tiny, 10, 0)));
        let f = core.on_mark("BTC", 1, 1);
        assert_eq!(f[0].body.as_ref().err(), Some(&"size_rounds_to_zero"));
        assert!(core.on_mark("BTC", 1, 2).is_empty());
    }
}
