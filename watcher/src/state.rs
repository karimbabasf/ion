//! The watcher's state machine, free of I/O: chain updates and marks go in, signed orders come out.
//! Everything that decides whether a stop is armed or fired lives here and is unit tested.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use k256::ecdsa::SigningKey;
use x25519_dalek::{PublicKey, StaticSecret};

use crate::accounts::{ConfigAccount, SecretAccount, StopAccount, SECRET_EMPTY, SECRET_STORED, STOP_LIVE};
use crate::config::ACTIVE;
use crate::hl;
use crate::keys::{open_pair, Seed, StoreSecretOffer};
use crate::rescue::RescueCipher;

/// Limit price distance from the mark for a fire (docs/g2-design.md: mark -/+ 5%).
pub const SLIPPAGE_BPS: u64 = 500;

/// Chain data older than this (from the start of the last full sweep) stops fires and heartbeats.
/// A watcher that cannot see cancels and backstop fires must look down, so the backstop takes over
/// instead of the watcher firing on stale state. Two sweep periods plus slack.
pub const CHAIN_MAX_AGE: Duration = Duration::from_secs(65);

/// A mark dated (by Hyperliquid's own clock) further back than this never fires, and while the
/// stream clock is this old no heartbeat goes out, so the backstop takes over. TLS stops a host
/// from forging marks but not from delaying them; a delayed stream would replay prices from before
/// a stop existed, and the fire (or its stalled report) would give the trigger away. Normal lag on
/// the Tokyo host: p99 1.75 s (2026-12-13, 500 ms clock requests), so 3 s leaves room for jitter.
pub const MARK_MAX_AGE_MS: u64 = 3_000;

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

/// Where the seed handshake with the MXE stands (`secret_state` in hello and hb).
#[derive(Clone, Copy, Debug, PartialEq)]
enum SeedState {
    /// Secret not read yet.
    Unknown,
    /// Secret is empty (first boot or a reset_secret): `offer` waits for store_secret.
    Offered,
    /// Secret is pending or stored, and not sealed to this watcher's epoch yet.
    Awaiting,
    /// The copy sealed to this watcher's epoch is our seed (or, on a later boot, the stored seed).
    Ready,
    /// The copy sealed to this watcher's epoch is not our seed, or did not decrypt.
    Mismatch,
}

struct Tracked {
    id: [u8; 16],
    epoch: u32,
    sealed: (u128, u8, [[u8; 32]; 2]),
    plain: StopPlain,
    signer: Option<SigningKey>,
    /// Marks dated before this (the end of the Solana second the stop was created in) never fire
    /// it: the price must come from after the stop existed.
    not_before_ms: u64,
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
    seed_state: SeedState,
    /// This watcher's seed: made for an offer, or decrypted from the MXE on a later boot.
    seed: Option<Seed>,
    /// The store_secret offer of `seed`, while the state is Offered.
    offer: Option<StoreSecretOffer>,
    /// `seed` came back from the MXE sealed to this watcher at least once. From then on trade keys
    /// derive from it for the life of the process, through a reset_secret or a mismatch, so armed
    /// stops keep firing with the keys their owners approved.
    confirmed: bool,
    stops: HashMap<[u8; 32], Tracked>,
    fired: HashSet<[u8; 16]>,
    /// The venue's perp list: lot sizes and asset ids (hl::Meta).
    meta: hl::Meta,
    last_nonce: u64,
    /// Start of the last sweep that read Config, Secret and every Stop.
    last_sweep: Option<Instant>,
    /// Newest Hyperliquid server time seen on the mark stream (ms).
    clock_ms: Option<u64>,
    /// Date of the last mark applied per coin index (ms, Hyperliquid's clock).
    mark_ms: HashMap<usize, u64>,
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
            seed_state: SeedState::Unknown,
            seed: None,
            offer: None,
            confirmed: false,
            stops: HashMap::new(),
            fired: HashSet::new(),
            meta: hl::Meta::default(),
            last_nonce: 0,
            last_sweep: None,
            clock_ms: None,
            mark_ms: HashMap::new(),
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
        match self.seed_state {
            SeedState::Unknown => "unknown",
            SeedState::Offered => "offered",
            SeedState::Awaiting => "awaiting_seal",
            SeedState::Ready => "ready",
            SeedState::Mismatch => "mismatch",
        }
    }

    pub fn offer(&self) -> Option<&StoreSecretOffer> {
        self.offer.as_ref()
    }

    /// The seed trade keys derive from: ours, once the MXE has sealed it back to us.
    pub fn seed(&self) -> Option<&Seed> {
        self.seed.as_ref().filter(|_| self.confirmed)
    }

    /// Stops that would fire on a crossing mark right now (decrypted, with a trade key).
    pub fn armed(&self) -> usize {
        self.stops.values().filter(|t| t.signer.is_some()).count()
    }

    /// Ids of the armed stops, sorted (heartbeat `ids`). Ids are public on chain; nothing else
    /// about a stop leaves this way.
    pub fn armed_ids(&self) -> Vec<[u8; 16]> {
        let mut ids: Vec<[u8; 16]> = self.stops.values().filter(|t| t.signer.is_some()).map(|t| t.id).collect();
        ids.sort_unstable();
        ids.dedup();
        ids
    }

    /// A sweep that started at `started` read every account and was applied.
    pub fn on_sweep(&mut self, started: Instant) {
        if self.last_sweep.is_none_or(|t| started > t) {
            self.last_sweep = Some(started);
        }
    }

    /// The chain view is recent enough to fire on and to report healthy.
    pub fn chain_fresh(&self) -> bool {
        self.last_sweep.is_some_and(|t| t.elapsed() < CHAIN_MAX_AGE)
    }

    /// A Hyperliquid server time from the mark stream. Never moves back (a reconnect can land on a
    /// server whose view lags the last one).
    pub fn on_clock(&mut self, server_ms: u64) {
        self.clock_ms = Some(self.clock_ms.map_or(server_ms, |c| c.max(server_ms)));
    }

    /// The mark stream is current enough to report healthy: its clock is under MARK_MAX_AGE_MS old.
    pub fn marks_fresh(&self, now_ms: u64) -> bool {
        self.clock_ms.is_some_and(|c| now_ms.saturating_sub(c) <= MARK_MAX_AGE_MS)
    }

    /// Age of the last applied mark per coin, by Hyperliquid's clock (heartbeat `mark_age_ms`).
    pub fn mark_ages(&self, now_ms: u64) -> Vec<(String, Option<u64>)> {
        let coins = self.config.as_ref().map(|c| c.coins.as_slice()).unwrap_or_default();
        coins.iter().enumerate().map(|(i, c)| (c.name.clone(), self.mark_ms.get(&i).map(|t| now_ms.saturating_sub(*t)))).collect()
    }

    pub fn set_meta(&mut self, m: hl::Meta) {
        self.meta = m;
    }

    /// The Hyperliquid asset a stop on Config coin `idx` trades, once three sources agree: the
    /// program's Config (name and hl_asset), the coin this image's profile pins at that index, and
    /// the venue's own meta. Asset ids differ between the venues (BTC is 3 on testnet, 0 on
    /// mainnet), so a disagreement means a deployment for another network or a reordered coin
    /// list; the coin then never arms and never fires, because the order would land on another
    /// market.
    pub fn coin_asset(&self, idx: usize) -> Result<u32, &'static str> {
        let c = self.config.as_ref().and_then(|cfg| cfg.coins.get(idx)).ok_or("coin not in config")?;
        let pin = ACTIVE.coin(idx as u8).ok_or("coin not pinned in this image")?;
        if pin.name != c.name || pin.hl_asset != c.hl_asset {
            return Err("config differs from the image's coin pins");
        }
        match self.meta.asset.get(&c.name) {
            Some(a) if *a == c.hl_asset => Ok(*a),
            Some(_) => Err("asset id differs from the venue's"),
            None => Err("venue does not list the coin"),
        }
    }

    /// Config coins this image refuses to trade, with the reason (logs and heartbeat `refused`).
    pub fn refused_coins(&self) -> Vec<(String, &'static str)> {
        let coins = self.config.as_ref().map(|c| c.coins.as_slice()).unwrap_or_default();
        coins.iter().enumerate().filter_map(|(i, c)| self.coin_asset(i).err().map(|e| (c.name.clone(), e))).collect()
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

    /// Moves the seed handshake on from the latest Config and Secret. The Secret is not write-once
    /// (`reset_secret` empties it), so every state has a way out:
    /// - Secret empty, from any state: offer the seed we hold, else a fresh one. A confirmed seed
    ///   must come back unchanged so every approved agent key survives the reset, and an unconfirmed
    ///   one keeps any earlier offer of it valid. Signing goes on with a confirmed seed meanwhile.
    /// - A copy sealed to this watcher's epoch, on every read: Ready if it is our seed (or we hold
    ///   none, on a later boot), else Mismatch. Deciding from each read, not from the path taken,
    ///   covers a reset and re-store between two reads, and a sweep older than a notification.
    /// - Otherwise (pending, or stored but not sealed to us): Awaiting, unless already Ready or
    ///   Mismatch, which hold until the next empty Secret or sealed copy.
    fn advance_seed(&mut self) {
        let Some(sec) = self.secret.clone() else { return };
        let next = if sec.status == SECRET_EMPTY {
            if self.seed_state == SeedState::Offered {
                return;
            }
            let seed = self.seed.get_or_insert_with(Seed::random);
            self.offer = Some(StoreSecretOffer::new(seed, &self.mxe_pub));
            SeedState::Offered
        } else if sec.status == SECRET_STORED && self.my_epoch() == Some(sec.sealed_epoch) {
            match open_pair(&self.cipher, &sec.sealed, sec.sealed_nonce, 0).map(Seed::from_elements) {
                Some(got) if self.seed.as_ref().is_none_or(|mine| *mine == got) => {
                    self.seed = Some(got);
                    self.confirmed = true;
                    SeedState::Ready
                }
                _ => SeedState::Mismatch,
            }
        } else if matches!(self.seed_state, SeedState::Ready | SeedState::Mismatch) {
            return;
        } else {
            SeedState::Awaiting
        };
        if next != SeedState::Offered {
            self.offer = None;
        }
        self.seed_state = next;
        self.derive_signers();
    }

    fn derive_signers(&mut self) {
        if let Some(seed) = self.seed.as_ref().filter(|_| self.confirmed) {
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
        // Entry orders stay off until fire dedup exists (docs/architecture.md, double fire). The
        // phone only seals reduce-only stops; anything else is a malleated ciphertext or a bug, and
        // arming it would let a fire open or grow a position on the key_id's account.
        if !plain.reduce_only {
            self.stops.remove(&addr);
            return Some("not reduce-only");
        }
        if self.coin_asset(plain.coin as usize).is_err() {
            self.stops.remove(&addr);
            return Some("coin refused");
        }
        let signer = self.seed().map(|s| s.trade_key(plain.key_id));
        let not_before_ms = (a.created_at.max(0) as u64 + 1).saturating_mul(1000);
        self.stops.insert(addr, Tracked { id: a.id, epoch: a.sealed_epoch, sealed, plain, signer, not_before_ms });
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

    /// A mark for `coin`, dated `mark_ms` by Hyperliquid's clock (see `marks::StreamClock`). Every
    /// armed stop it crosses fires once, here and now.
    pub fn on_mark(&mut self, coin: &str, mark_e8: u64, mark_ms: u64, now_ms: u64) -> Vec<Fire> {
        if !self.chain_fresh() {
            return vec![];
        }
        let Some(cfg) = &self.config else { return vec![] };
        let Some(idx) = cfg.coins.iter().position(|c| c.name == coin) else { return vec![] };
        let Ok(asset) = self.coin_asset(idx) else { return vec![] };
        // A delayed stream (stale date) or a lagging server after a reconnect (older than a mark
        // already applied) is not acted on.
        if now_ms.saturating_sub(mark_ms) > MARK_MAX_AGE_MS || self.mark_ms.get(&idx).is_some_and(|t| mark_ms < *t) {
            return vec![];
        }
        self.mark_ms.insert(idx, mark_ms);
        let hits: Vec<[u8; 32]> = self
            .stops
            .iter()
            .filter(|(_, t)| t.signer.is_some() && t.plain.coin as usize == idx && mark_ms >= t.not_before_ms && t.plain.crossed(mark_e8))
            .map(|(a, _)| *a)
            .collect();
        let szd = self.meta.sz_decimals.get(coin).copied();
        let mut out = Vec::new();
        for addr in hits {
            let t = self.stops.remove(&addr).unwrap();
            self.fired.insert(t.id);
            let body = (|| {
                let szd = szd.ok_or("no_meta")?;
                let sz_e8 = hl::floor_size(t.plain.size, szd).ok_or("size_rounds_to_zero")?;
                let px_e8 = hl::fire_limit(mark_e8, t.plain.is_buy, SLIPPAGE_BPS, szd);
                // Every order this enclave signs is reduce-only, whatever the stop decoded to.
                let order = hl::Order { asset, is_buy: t.plain.is_buy, px_e8, sz_e8, reduce_only: true };
                let action = hl::order_action(&order);
                self.last_nonce = now_ms.max(self.last_nonce + 1);
                let sig = hl::sign_l1(t.signer.as_ref().unwrap(), &action, self.last_nonce);
                Ok(hl::exchange_body(&action, self.last_nonce, &sig))
            })();
            out.push(Fire { id: t.id, body });
        }
        out
    }

    /// The agent address for a key_id (trade_key requests). Only while Ready: an agent approved
    /// for a seed the MXE does not hold would die with this process.
    pub fn trade_key_address(&self, key_id: u64) -> Option<[u8; 20]> {
        if self.seed_state != SeedState::Ready {
            return None;
        }
        self.seed().map(|s| hl::address(&s.trade_key(key_id)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::{build, parse_config, parse_secret, parse_stop, SECRET_STORED};
    use crate::rescue::encrypt_u128s;

    /// "Now" for marks: a mark dated now, past every test stop's creation second.
    const NOW: u64 = 1_700_000_000_000;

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

    /// The active profile's asset id for Config coin `index` (BTC 0, ETH 1), so every test runs
    /// unchanged under each feature set.
    fn asset(index: u8) -> u32 {
        ACTIVE.coin(index).unwrap().hl_asset
    }

    /// The venue's meta as the enclave reads it: lot sizes, and BTC and ETH at their pinned ids.
    fn meta(btc: u32, eth: u32) -> hl::Meta {
        hl::Meta {
            sz_decimals: [("BTC".to_string(), 5), ("ETH".to_string(), 4)].into(),
            asset: [("BTC".to_string(), btc), ("ETH".to_string(), eth)].into(),
        }
    }

    fn setup() -> (Core, Mxe) {
        let mxe = Mxe::new();
        let mut core = Core::new(StaticSecret::from([0x11; 32]), mxe.public);
        core.set_meta(meta(asset(0), asset(1)));
        let me = core.x25519_pub;
        core.on_config(parse_config(&build::config(me, 3, &[("BTC", asset(0)), ("ETH", asset(1))])).unwrap());
        core.on_sweep(Instant::now());
        (core, mxe)
    }

    fn empty_secret() -> SecretAccount {
        parse_secret(&build::secret(0, 0, 0, [[0; 32]; 2])).unwrap()
    }

    /// What the MXE learns from the current offer: the offered seed's elements.
    fn offered_seed(core: &Core, mxe: &Mxe) -> [u128; 2] {
        let offer = core.offer().unwrap();
        let shared = mxe.secret.diffie_hellman(&PublicKey::from(offer.pubkey)).to_bytes();
        open_pair(&RescueCipher::from_shared_secret(&shared), &offer.cts, u128::from_le_bytes(offer.nonce), 0).unwrap()
    }

    /// The relayer's part: store_secret with the current offer (pending, then stored), then
    /// seal_secret to epoch 3 at `nonce`. Returns the seed the offer carried.
    fn store_and_seal(core: &mut Core, mxe: &Mxe, nonce: u128) -> [u128; 2] {
        let seed = offered_seed(core, mxe);
        core.on_secret(parse_secret(&build::secret(1, 0, 0, [[0; 32]; 2])).unwrap());
        assert_eq!(core.secret_state(), "awaiting_seal");
        assert!(core.offer().is_none());
        let sealed = mxe.seal(&core.x25519_pub, &seed, nonce);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, nonce, [sealed[0], sealed[1]])).unwrap());
        seed
    }

    /// Runs the seed to Ready through the real flow: offer, store, seal to epoch 3.
    fn ready(core: &mut Core, mxe: &Mxe) {
        core.on_secret(empty_secret());
        store_and_seal(core, mxe, 1001);
        assert_eq!(core.secret_state(), "ready");
    }

    fn stop_account(core: &Core, mxe: &Mxe, id: u8, plain: &StopPlain, nonce: u128, index: usize) -> StopAccount {
        stop_created(core, mxe, id, plain, nonce, index, 0)
    }

    fn stop_created(core: &Core, mxe: &Mxe, id: u8, plain: &StopPlain, nonce: u128, index: usize, created_at: i64) -> StopAccount {
        // reseal_all layout: the stop's two elements sit at `index` of a longer output.
        let mut values = vec![0u128; index];
        values.extend(plain.pack());
        let cts = mxe.seal(&core.x25519_pub, &values, nonce);
        parse_stop(&build::stop_created([id; 16], STOP_LIVE, 3, nonce, index as u8, [cts[index], cts[index + 1]], created_at)).unwrap()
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
    fn reset_while_awaiting_offers_a_seed_and_completes_the_round_trip() {
        let (mut core, mxe) = setup();
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 2, 6, [[0; 32]; 2])).unwrap());
        assert_eq!(core.secret_state(), "awaiting_seal");
        assert!(core.offer().is_none());
        core.on_secret(empty_secret());
        assert_eq!(core.secret_state(), "offered");
        let seed = store_and_seal(&mut core, &mxe, 7);
        assert_eq!(core.secret_state(), "ready");
        assert!(core.seed().unwrap() == &Seed::from_elements(seed));
    }

    #[test]
    fn reset_after_a_mismatch_re_offers_our_seed_with_a_new_offer() {
        let (mut core, mxe) = setup();
        core.on_secret(empty_secret());
        let ours = offered_seed(&core, &mxe);
        let first = core.offer().map(|o| (o.pubkey, o.nonce)).unwrap();
        let sealed = mxe.seal(&core.x25519_pub, &[1, 2], 5);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 5, [sealed[0], sealed[1]])).unwrap());
        assert_eq!(core.secret_state(), "mismatch");
        core.on_secret(empty_secret());
        assert_eq!(core.secret_state(), "offered");
        assert_ne!(core.offer().map(|o| (o.pubkey, o.nonce)).unwrap(), first, "one-time key and nonce per offer");
        assert_eq!(store_and_seal(&mut core, &mxe, 8), ours, "an earlier offer of the seed stays valid");
        assert_eq!(core.secret_state(), "ready");
    }

    #[test]
    fn reset_from_ready_re_offers_the_same_seed_and_keeps_firing() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        let agent = core.trade_key_address(77).unwrap();
        core.on_stop([1; 32], Some(stop_account(&core, &mxe, 1, &btc_stop(), 555, 0)));
        core.on_secret(empty_secret());
        assert_eq!(core.secret_state(), "offered");
        assert!(core.trade_key_address(77).is_none(), "no new agents until the MXE holds the seed again");
        // A stop sealed meanwhile still arms; both fire with the keys their owners approved.
        core.on_stop([2; 32], Some(stop_account(&core, &mxe, 2, &btc_stop(), 556, 0)));
        assert_eq!(core.armed_ids(), vec![[1; 16], [2; 16]]);
        let fires = core.on_mark("BTC", 1, NOW, NOW);
        assert_eq!(fires.len(), 2);
        assert!(fires.iter().all(|f| f.body.is_ok()));
        let seed = store_and_seal(&mut core, &mxe, 2001);
        assert_eq!(core.secret_state(), "ready");
        assert!(core.seed().unwrap() == &Seed::from_elements(seed), "the offer carried the confirmed seed");
        assert_eq!(core.trade_key_address(77), Some(agent));
    }

    #[test]
    fn every_sealed_copy_is_checked_against_our_seed() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        core.on_stop([1; 32], Some(stop_account(&core, &mxe, 1, &btc_stop(), 555, 0)));
        // A sweep that read the Secret before the seal, then a current read of the same copy.
        core.on_secret(empty_secret());
        let same = mxe.seal(&core.x25519_pub, &core.seed().unwrap().to_elements(), 1001);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 1001, [same[0], same[1]])).unwrap());
        assert_eq!(core.secret_state(), "ready", "decided from the read, not stuck awaiting");
        assert!(core.offer().is_none());
        // seal_secret again: our seed under a newer nonce.
        let ours = mxe.seal(&core.x25519_pub, &core.seed().unwrap().to_elements(), 1002);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 1002, [ours[0], ours[1]])).unwrap());
        assert_eq!(core.secret_state(), "ready");
        // reset_secret, store_secret of another seed and seal_secret, all between two reads.
        let other = mxe.seal(&core.x25519_pub, &[3, 4], 3001);
        core.on_secret(parse_secret(&build::secret(SECRET_STORED, 3, 3001, [other[0], other[1]])).unwrap());
        assert_eq!(core.secret_state(), "mismatch");
        assert!(core.trade_key_address(77).is_none());
        assert_eq!(core.on_mark("BTC", 1, NOW, NOW).len(), 1, "armed stops still fire with the confirmed seed");
    }

    #[test]
    fn stale_chain_data_holds_fires_until_a_sweep_lands() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        core.on_stop([1; 32], Some(stop_account(&core, &mxe, 1, &btc_stop(), 555, 0)));
        core.last_sweep = Instant::now().checked_sub(CHAIN_MAX_AGE + Duration::from_secs(1));
        assert!(!core.chain_fresh());
        assert!(core.on_mark("BTC", 1, NOW, NOW).is_empty(), "a cancel may be in the chain data it cannot see");
        assert_eq!(core.armed(), 1, "held, not dropped");
        core.on_sweep(Instant::now().checked_sub(CHAIN_MAX_AGE * 2).unwrap());
        assert!(!core.chain_fresh(), "an older sweep never moves freshness back");
        core.on_sweep(Instant::now());
        assert_eq!(core.on_mark("BTC", 1, NOW, NOW).len(), 1);
    }

    #[test]
    fn armed_ids_are_sorted() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        for id in [9u8, 3, 6] {
            core.on_stop([id; 32], Some(stop_account(&core, &mxe, id, &btc_stop(), 100 + id as u128, 0)));
        }
        assert_eq!(core.armed_ids(), vec![[3; 16], [6; 16], [9; 16]]);
    }

    #[test]
    fn arms_fires_once_and_signs_with_the_derived_key() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        // Index 4 of a 10-element reseal output: positions 4 and 5 straddle two counter blocks.
        let acct = stop_account(&core, &mxe, 1, &btc_stop(), 555, 4);
        assert_eq!(core.on_stop([1; 32], Some(acct.clone())), None);
        assert_eq!(core.armed(), 1);
        assert!(core.on_mark("BTC", 90_001 * 100_000_000, NOW, NOW).is_empty(), "above the trigger");
        assert!(core.on_mark("ETH", 1, NOW, NOW).is_empty(), "other coin");
        let fires = core.on_mark("BTC", 89_999 * 100_000_000, NOW, NOW);
        assert_eq!(fires.len(), 1);
        let body = fires[0].body.as_ref().unwrap();
        // Sell IOC at mark - 5%, rounded up to 5 significant figures; size floored to 5 decimals.
        assert!(body.contains(r#""b":false,"p":"85500","s":"0.00123","r":true"#), "{body}");
        assert!(body.contains(r#""nonce":1700000000000"#));
        // The signature recovers to the trade key the seed derives for key_id 77.
        let v: serde_json::Value = serde_json::from_str(body).unwrap();
        let action = crate::hl::order_action(&crate::hl::Order { asset: asset(0), is_buy: false, px_e8: 85_500 * 100_000_000, sz_e8: 123_000, reduce_only: true });
        assert!(body.contains(&format!(r#""a":{},"#, asset(0))), "the profile's BTC asset id: {body}");
        // Signed for the image's venue: source "b" on devnet, "a" on staging and mainnet.
        let digest = crate::hl::l1_digest(&action, 1_700_000_000_000, crate::hl::SOURCE, None);
        let sig = k256::ecdsa::Signature::from_slice(&[hex::decode(&v["signature"]["r"].as_str().unwrap()[2..]).unwrap(), hex::decode(&v["signature"]["s"].as_str().unwrap()[2..]).unwrap()].concat()).unwrap();
        let recid = k256::ecdsa::RecoveryId::from_byte(v["signature"]["v"].as_u64().unwrap() as u8 - 27).unwrap();
        let vk = k256::ecdsa::VerifyingKey::recover_from_prehash(&digest, &sig, recid).unwrap();
        assert_eq!(vk, *core.seed().unwrap().trade_key(77).verifying_key());
        // Never twice, even if the chain still shows it live.
        assert!(core.on_mark("BTC", 1, NOW, NOW).is_empty());
        core.on_stop([1; 32], Some(acct));
        assert_eq!(core.armed(), 0);
    }

    #[test]
    fn stops_wait_for_the_seed_and_drop_on_close_epoch_or_status() {
        let (mut core, mxe) = setup();
        let acct = stop_account(&core, &mxe, 2, &btc_stop(), 7, 0);
        core.on_stop([2; 32], Some(acct.clone()));
        assert_eq!(core.armed(), 0, "no seed yet");
        assert!(core.on_mark("BTC", 1, NOW, NOW).is_empty());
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

    /// I2: hidden orders are reduce-only while entry orders are off. A sealed stop that says
    /// otherwise (a malleated ciphertext from the operator, or a client bug) never arms and never
    /// becomes an order, so a fire can only shrink a position, never open or grow one.
    #[test]
    fn a_stop_that_is_not_reduce_only_never_arms_or_orders() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        let entry = StopPlain { reduce_only: false, ..btc_stop() };
        assert_eq!(core.on_stop([6; 32], Some(stop_account(&core, &mxe, 6, &entry, 11, 0))), Some("not reduce-only"));
        assert_eq!(core.armed(), 0);
        assert!(core.armed_ids().is_empty(), "not reported as watched");
        assert!(core.on_mark("BTC", 1, NOW, NOW).is_empty(), "a crossing mark sends nothing");
        // The same stop sealed reduce-only arms and fires with r:true.
        core.on_stop([7; 32], Some(stop_account(&core, &mxe, 7, &btc_stop(), 12, 0)));
        let fires = core.on_mark("BTC", 1, NOW, NOW);
        assert_eq!(fires.len(), 1);
        assert!(fires[0].body.as_ref().unwrap().contains(r#""r":true"#));
    }

    /// I4: a host that delays the Hyperliquid stream replays old prices. A mark dated more than
    /// MARK_MAX_AGE_MS before now never fires; the stop stays armed for a current one.
    #[test]
    fn a_delayed_mark_never_fires() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        core.on_stop([1; 32], Some(stop_account(&core, &mxe, 1, &btc_stop(), 555, 0)));
        assert!(core.on_mark("BTC", 1, NOW - MARK_MAX_AGE_MS - 1, NOW).is_empty(), "a crossing price from 3 s ago");
        assert_eq!(core.armed(), 1, "held, not dropped");
        assert_eq!(core.on_mark("BTC", 1, NOW - MARK_MAX_AGE_MS, NOW).len(), 1);
    }

    /// I4: dates never go back per coin. Within one connection TLS keeps the order; a reconnect can
    /// reach a server whose view lags the last one, and its older prices are not replayed.
    #[test]
    fn a_mark_older_than_one_applied_never_fires() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        core.on_stop([1; 32], Some(stop_account(&core, &mxe, 1, &btc_stop(), 555, 0)));
        assert!(core.on_mark("BTC", 95_000 * 100_000_000, NOW, NOW).is_empty(), "above the trigger");
        assert!(core.on_mark("BTC", 1, NOW - 1, NOW).is_empty(), "an older crossing price");
        assert_eq!(core.armed(), 1);
        assert_eq!(core.on_mark("BTC", 1, NOW, NOW + 5).len(), 1, "same date is not older");
    }

    /// I4: never fire a stop on a price from before the stop existed (the enclave's twin of the
    /// program's WindowBeforeStop rule). created_at has whole-second resolution, so the mark must
    /// be dated after the end of that second.
    #[test]
    fn a_mark_from_before_the_stop_existed_never_fires_it() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        let created = (NOW / 1000) as i64;
        core.on_stop([1; 32], Some(stop_created(&core, &mxe, 1, &btc_stop(), 555, 0, created)));
        assert!(core.on_mark("BTC", 1, NOW + 999, NOW + 999).is_empty(), "inside the creation second");
        assert_eq!(core.armed(), 1);
        assert_eq!(core.on_mark("BTC", 1, NOW + 1000, NOW + 1000).len(), 1);
    }

    /// I4: heartbeats need a current stream clock; mark ages come from Hyperliquid's clock.
    #[test]
    fn heartbeat_freshness_follows_the_stream_clock() {
        let (mut core, _) = setup();
        assert!(!core.marks_fresh(NOW), "no clock yet");
        core.on_clock(NOW - MARK_MAX_AGE_MS - 1);
        assert!(!core.marks_fresh(NOW));
        core.on_clock(NOW - 10);
        assert!(core.marks_fresh(NOW));
        core.on_clock(NOW - 5_000);
        assert!(core.marks_fresh(NOW), "an older answer never moves the clock back");
        core.on_mark("BTC", 95_000 * 100_000_000, NOW - 200, NOW);
        assert_eq!(core.mark_ages(NOW), vec![("BTC".to_string(), Some(200)), ("ETH".to_string(), None)]);
    }

    #[test]
    fn tiny_size_fires_once_with_an_error() {
        let (mut core, mxe) = setup();
        ready(&mut core, &mxe);
        let tiny = StopPlain { size: 999, ..btc_stop() };
        core.on_stop([5; 32], Some(stop_account(&core, &mxe, 5, &tiny, 10, 0)));
        let f = core.on_mark("BTC", 1, NOW, NOW);
        assert_eq!(f[0].body.as_ref().err(), Some(&"size_rounds_to_zero"));
        assert!(core.on_mark("BTC", 1, NOW, NOW).is_empty());
    }

    /// Mainnet blocker 8 (check hl_asset against the venue's meta), and the mixed-network case it
    /// stands for: a Config written for the other venue (BTC 3 is testnet's id; on mainnet it is
    /// another market), a venue whose meta disagrees, or a reordered coin list. The coin is
    /// refused: its stops never arm and a crossing mark sends nothing. The other coin still works.
    #[test]
    fn a_coin_whose_asset_id_disagrees_never_arms_or_fires() {
        let other_venue = if asset(0) == 3 { 0 } else { 3 };
        for (case, cfg_btc, venue_btc) in [("config from the other venue", other_venue, asset(0)), ("venue meta disagrees", asset(0), other_venue)] {
            let (mut core, mxe) = setup();
            core.set_meta(meta(venue_btc, asset(1)));
            let me = core.x25519_pub;
            core.on_config(parse_config(&build::config(me, 3, &[("BTC", cfg_btc), ("ETH", asset(1))])).unwrap());
            ready(&mut core, &mxe);
            assert!(core.coin_asset(0).is_err(), "{case}");
            assert_eq!(core.refused_coins().len(), 1, "{case}: only BTC");
            assert_eq!(core.refused_coins()[0].0, "BTC", "{case}");
            assert_eq!(core.on_stop([1; 32], Some(stop_account(&core, &mxe, 1, &btc_stop(), 555, 0))), Some("coin refused"), "{case}");
            assert!(core.on_mark("BTC", 1, NOW, NOW).is_empty(), "{case}: nothing sent");
            let eth = StopPlain { coin: 1, ..btc_stop() };
            assert_eq!(core.on_stop([2; 32], Some(stop_account(&core, &mxe, 2, &eth, 556, 0))), None, "{case}: ETH still arms");
            assert_eq!(core.on_mark("ETH", 1, NOW, NOW).len(), 1, "{case}");
        }
        // Coins swapped in Config: both names sit at the wrong index for this image's pins.
        let (mut core, _) = setup();
        let me = core.x25519_pub;
        core.on_config(parse_config(&build::config(me, 3, &[("ETH", asset(1)), ("BTC", asset(0))])).unwrap());
        assert_eq!(core.refused_coins().len(), 2);
        // No meta loaded yet: nothing is verified, nothing trades.
        let (mut core, _) = setup();
        core.set_meta(hl::Meta::default());
        assert_eq!(core.refused_coins().len(), 2);
    }

    #[test]
    fn a_matching_deployment_refuses_no_coin() {
        let (core, _) = setup();
        assert!(core.refused_coins().is_empty());
        assert_eq!(core.coin_asset(0), Ok(asset(0)));
        assert_eq!(core.coin_asset(1), Ok(asset(1)));
        assert!(core.coin_asset(2).is_err(), "not in this Config");
    }
}
