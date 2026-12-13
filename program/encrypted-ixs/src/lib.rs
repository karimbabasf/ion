use arcis::*;

// Ion G2 circuits. The contract (types, packing, batch sizes) is docs/g2-design.md.
//
// Every output owned by `Mxe` or by the watcher's key is encrypted with the nonce the program
// passes in plus one (`from_arcis` calls `next_cipher`). The program, never the caller, supplies
// those nonces from `Config.nonce_counter`, so no (key, nonce) pair is ever used twice.
#[encrypted]
mod circuits {
    use arcis::*;

    /// One hidden stop. Field order is the encryption order.
    #[derive(Copy, Clone)]
    pub struct StopData {
        pub key_id: u64,
        pub coin: u8,
        pub is_buy: bool,
        pub above: bool,
        pub reduce_only: bool,
        pub trigger: u64,
        pub size: u64,
        pub cancel_key: u128,
    }

    /// The watcher's view of a stop, two field elements:
    /// e0 = trigger + size * 2^64
    /// e1 = key_id + coin * 2^64 + is_buy * 2^72 + above * 2^73 + reduce_only * 2^74
    fn pack(s: StopData) -> [u128; 2] {
        let e0 = (s.trigger as u128) + ((s.size as u128) << 64);
        let mut e1 = (s.key_id as u128) + ((s.coin as u128) << 64);
        if s.is_buy {
            e1 += 1u128 << 72;
        }
        if s.above {
            e1 += 1u128 << 73;
        }
        if s.reduce_only {
            e1 += 1u128 << 74;
        }
        [e0, e1]
    }

    /// Fires when the window's high (above) or low (below) for the stop's coin crosses the
    /// trigger. A coin outside 0..4, or one the window did not update, sees h = 0 and
    /// l = u64::MAX, so it never fires.
    fn fired(s: StopData, high: [u64; 4], low: [u64; 4]) -> bool {
        let mut h: u64 = 0;
        let mut l: u64 = 18446744073709551615u64;
        for i in 0..4 {
            if s.coin == i as u8 {
                h = high[i];
                l = low[i];
            }
        }
        let up = h >= s.trigger;
        let down = l <= s.trigger;
        (s.above && up) || (!s.above && down)
    }

    /// Phone input (encrypted to the MXE with the phone's ephemeral key) re-encrypted for
    /// storage under the MXE key.
    #[instruction]
    pub fn add_stop(input: Enc<Shared, StopData>, mxe: Mxe) -> Enc<Mxe, StopData> {
        mxe.from_arcis(input.to_arcis())
    }

    /// One stored stop sealed to the watcher's X25519 key.
    #[instruction]
    pub fn seal_to_watcher(stop: Enc<Mxe, StopData>, watcher: Shared) -> Enc<Shared, [u128; 2]> {
        watcher.from_arcis(pack(stop.to_arcis()))
    }

    /// Five stored stops sealed to the watcher in one output; stop k sits at elements 2k, 2k+1.
    /// The program repeats the last stop to fill a short batch.
    #[instruction]
    pub fn reseal_all(
        s0: Enc<Mxe, StopData>,
        s1: Enc<Mxe, StopData>,
        s2: Enc<Mxe, StopData>,
        s3: Enc<Mxe, StopData>,
        s4: Enc<Mxe, StopData>,
        watcher: Shared,
    ) -> Enc<Shared, [u128; 10]> {
        let a = pack(s0.to_arcis());
        let b = pack(s1.to_arcis());
        let c = pack(s2.to_arcis());
        let d = pack(s3.to_arcis());
        let e = pack(s4.to_arcis());
        watcher.from_arcis([a[0], a[1], b[0], b[1], c[0], c[1], d[0], d[1], e[0], e[1]])
    }

    /// Eight stored stops against one verified price window; bit k of the revealed mask is
    /// stop k firing. The program repeats the last stop to fill a short batch.
    #[instruction]
    pub fn check(
        s0: Enc<Mxe, StopData>,
        s1: Enc<Mxe, StopData>,
        s2: Enc<Mxe, StopData>,
        s3: Enc<Mxe, StopData>,
        s4: Enc<Mxe, StopData>,
        s5: Enc<Mxe, StopData>,
        s6: Enc<Mxe, StopData>,
        s7: Enc<Mxe, StopData>,
        high: [u64; 4],
        low: [u64; 4],
    ) -> u8 {
        let stops = [
            s0.to_arcis(),
            s1.to_arcis(),
            s2.to_arcis(),
            s3.to_arcis(),
            s4.to_arcis(),
            s5.to_arcis(),
            s6.to_arcis(),
            s7.to_arcis(),
        ];
        let mut mask: u8 = 0;
        for k in 0..8 {
            if fired(stops[k], high, low) {
                mask += 1u8 << k;
            }
        }
        mask.reveal()
    }

    /// Reveals only whether the phone's cancel key matches the stored one.
    #[instruction]
    pub fn cancel_stop(stop: Enc<Mxe, StopData>, key: Enc<Shared, u128>) -> bool {
        (stop.to_arcis().cancel_key == key.to_arcis()).reveal()
    }

    /// The watcher's 32-byte trade-key seed (two little-endian u128 halves) stored under the
    /// MXE key.
    #[instruction]
    pub fn store_secret(seed: Enc<Shared, [u128; 2]>, mxe: Mxe) -> Enc<Mxe, [u128; 2]> {
        mxe.from_arcis(seed.to_arcis())
    }

    /// The stored seed sealed to the current watcher key.
    #[instruction]
    pub fn seal_secret(seed: Enc<Mxe, [u128; 2]>, watcher: Shared) -> Enc<Shared, [u128; 2]> {
        watcher.from_arcis(seed.to_arcis())
    }
}
