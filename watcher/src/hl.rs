//! Hyperliquid testnet: L1 agent signing, the order action, and the price and size wire rules.
//!
//! One value tree builds both the msgpack that is hashed and the JSON that is posted, so the
//! posted action cannot drift from the signed one (same design as the iPhone signer in
//! `ios/Ion/Hyperliquid/`). Pinned by the Python SDK vectors G1 uses (`ios/IonTests/HLSignerTests.swift`).

use k256::ecdsa::SigningKey;
use sha3::{Digest, Keccak256};

/// Phantom-agent source for L1 actions on testnet ("a" is mainnet, never used here).
pub const SOURCE: &str = "b";
pub const EXCHANGE_HOST: &str = "api.hyperliquid-testnet.xyz";

pub fn keccak(data: &[u8]) -> [u8; 32] {
    Keccak256::digest(data).into()
}

/// An ordered msgpack/JSON value. Map keys keep insertion order: it is part of the hash.
#[derive(Clone, Debug, PartialEq)]
pub enum Val {
    Nil,
    Bool(bool),
    Int(i64),
    Str(String),
    Arr(Vec<Val>),
    Map(Vec<(String, Val)>),
}

pub fn map(entries: Vec<(&str, Val)>) -> Val {
    Val::Map(entries.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
}

pub fn s(x: &str) -> Val {
    Val::Str(x.to_string())
}

impl Val {
    /// msgpack as Python's `msgpack.packb` writes it: shortest ints, str8 from 32 bytes.
    pub fn msgpack(&self) -> Vec<u8> {
        let mut out = Vec::new();
        self.pack(&mut out);
        out
    }

    fn pack(&self, out: &mut Vec<u8>) {
        match self {
            Val::Nil => out.push(0xc0),
            Val::Bool(b) => out.push(if *b { 0xc3 } else { 0xc2 }),
            Val::Int(n) => pack_int(*n, out),
            Val::Str(st) => {
                let b = st.as_bytes();
                let n = b.len();
                if n < 32 {
                    out.push(0xa0 | n as u8);
                } else if n <= 0xff {
                    out.extend([0xd9, n as u8]);
                } else if n <= 0xffff {
                    out.push(0xda);
                    out.extend((n as u16).to_be_bytes());
                } else {
                    out.push(0xdb);
                    out.extend((n as u32).to_be_bytes());
                }
                out.extend(b);
            }
            Val::Arr(items) => {
                header(items.len(), 0x90, 0xdc, 0xdd, out);
                for i in items {
                    i.pack(out);
                }
            }
            Val::Map(entries) => {
                header(entries.len(), 0x80, 0xde, 0xdf, out);
                for (k, v) in entries {
                    Val::Str(k.clone()).pack(out);
                    v.pack(out);
                }
            }
        }
    }

    pub fn json(&self) -> String {
        let mut out = String::new();
        self.write_json(&mut out);
        out
    }

    fn write_json(&self, out: &mut String) {
        match self {
            Val::Nil => out.push_str("null"),
            Val::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            Val::Int(n) => out.push_str(&n.to_string()),
            Val::Str(st) => out.push_str(&serde_json::to_string(st).unwrap()),
            Val::Arr(items) => {
                out.push('[');
                for (i, v) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    v.write_json(out);
                }
                out.push(']');
            }
            Val::Map(entries) => {
                out.push('{');
                for (i, (k, v)) in entries.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    out.push_str(&serde_json::to_string(k).unwrap());
                    out.push(':');
                    v.write_json(out);
                }
                out.push('}');
            }
        }
    }
}

fn header(n: usize, fix: u8, t16: u8, t32: u8, out: &mut Vec<u8>) {
    if n < 16 {
        out.push(fix | n as u8);
    } else if n <= 0xffff {
        out.push(t16);
        out.extend((n as u16).to_be_bytes());
    } else {
        out.push(t32);
        out.extend((n as u32).to_be_bytes());
    }
}

fn pack_int(n: i64, out: &mut Vec<u8>) {
    if n >= 0 {
        let u = n as u64;
        if u < 0x80 {
            out.push(u as u8);
        } else if u <= 0xff {
            out.extend([0xcc, u as u8]);
        } else if u <= 0xffff {
            out.push(0xcd);
            out.extend((u as u16).to_be_bytes());
        } else if u <= 0xffff_ffff {
            out.push(0xce);
            out.extend((u as u32).to_be_bytes());
        } else {
            out.push(0xcf);
            out.extend(u.to_be_bytes());
        }
    } else if n >= -32 {
        out.push(n as i8 as u8);
    } else if n >= -0x80 {
        out.extend([0xd0, n as i8 as u8]);
    } else if n >= -0x8000 {
        out.push(0xd1);
        out.extend((n as i16).to_be_bytes());
    } else if n >= -0x8000_0000 {
        out.push(0xd2);
        out.extend((n as i32).to_be_bytes());
    } else {
        out.push(0xd3);
        out.extend(n.to_be_bytes());
    }
}

/// keccak(msgpack(action) || nonce BE || 0x00, or 0x01 || vault address).
pub fn action_hash(action: &Val, nonce: u64, vault: Option<[u8; 20]>) -> [u8; 32] {
    let mut data = action.msgpack();
    data.extend(nonce.to_be_bytes());
    match vault {
        None => data.push(0x00),
        Some(v) => {
            data.push(0x01);
            data.extend(v);
        }
    }
    keccak(&data)
}

fn word_u64(n: u64) -> [u8; 32] {
    let mut w = [0u8; 32];
    w[24..].copy_from_slice(&n.to_be_bytes());
    w
}

/// EIP-712 domain "Exchange", version "1", chain id 1337, zero verifying contract.
fn exchange_domain() -> [u8; 32] {
    let mut enc = keccak(b"EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)").to_vec();
    enc.extend(keccak(b"Exchange"));
    enc.extend(keccak(b"1"));
    enc.extend(word_u64(1337));
    enc.extend([0u8; 32]);
    keccak(&enc)
}

/// The digest an agent key signs for an L1 action: EIP-712 Agent{source, connectionId}.
pub fn l1_digest(action: &Val, nonce: u64, source: &str, vault: Option<[u8; 20]>) -> [u8; 32] {
    let mut st = keccak(b"Agent(string source,bytes32 connectionId)").to_vec();
    st.extend(keccak(source.as_bytes()));
    st.extend(action_hash(action, nonce, vault));
    let mut d = vec![0x19, 0x01];
    d.extend(exchange_domain());
    d.extend(keccak(&st));
    keccak(&d)
}

/// r, s (32 bytes each, big-endian, low-s) and v = 27 or 28, as Hyperliquid posts them.
#[derive(Clone, Debug, PartialEq)]
pub struct Sig {
    pub r: [u8; 32],
    pub s: [u8; 32],
    pub v: u8,
}

impl Sig {
    pub fn wire(&self) -> Val {
        map(vec![
            ("r", Val::Str(format!("0x{}", hex::encode(self.r)))),
            ("s", Val::Str(format!("0x{}", hex::encode(self.s)))),
            ("v", Val::Int(self.v as i64)),
        ])
    }
}

pub fn sign_digest(key: &SigningKey, digest: &[u8; 32]) -> Sig {
    // RFC 6979 nonces, s normalized low, recovery id adjusted to match: the same as eth_account.
    let (sig, recid) = key.sign_prehash_recoverable(digest).expect("32-byte prehash");
    let b = sig.to_bytes();
    Sig {
        r: b[..32].try_into().unwrap(),
        s: b[32..].try_into().unwrap(),
        v: 27 + recid.to_byte(),
    }
}

pub fn sign_l1(key: &SigningKey, action: &Val, nonce: u64) -> Sig {
    sign_digest(key, &l1_digest(action, nonce, SOURCE, None))
}

/// The 20-byte Ethereum address of a secp256k1 key.
pub fn address(key: &SigningKey) -> [u8; 20] {
    let point = key.verifying_key().to_encoded_point(false);
    keccak(&point.as_bytes()[1..])[12..].try_into().unwrap()
}

pub fn address_hex(addr: &[u8; 20]) -> String {
    format!("0x{}", hex::encode(addr))
}

/// One IOC limit order, the only L1 action the watcher sends.
pub struct Order {
    pub asset: u32,
    pub is_buy: bool,
    /// Price and size in units of 1e-8, already on the venue's grid.
    pub px_e8: u64,
    pub sz_e8: u64,
    pub reduce_only: bool,
}

pub fn order_action(o: &Order) -> Val {
    map(vec![
        ("type", s("order")),
        (
            "orders",
            Val::Arr(vec![map(vec![
                ("a", Val::Int(o.asset as i64)),
                ("b", Val::Bool(o.is_buy)),
                ("p", Val::Str(wire(o.px_e8))),
                ("s", Val::Str(wire(o.sz_e8))),
                ("r", Val::Bool(o.reduce_only)),
                ("t", map(vec![("limit", map(vec![("tif", s("Ioc"))]))])),
            ])]),
        ),
        ("grouping", s("na")),
    ])
}

/// The body for POST /exchange.
pub fn exchange_body(action: &Val, nonce: u64, sig: &Sig) -> String {
    map(vec![("action", action.clone()), ("nonce", Val::Int(nonce as i64)), ("signature", sig.wire())]).json()
}

// ---- wire rules (perps), integer arithmetic in units of 1e-8 ----

const E8: u64 = 100_000_000;

/// Decimal text with no exponent and no trailing zeros: 150000000 -> "1.5".
pub fn wire(x_e8: u64) -> String {
    let whole = x_e8 / E8;
    let frac = x_e8 % E8;
    if frac == 0 {
        return whole.to_string();
    }
    let f = format!("{frac:08}");
    format!("{whole}.{}", f.trim_end_matches('0'))
}

/// Parses a non-negative decimal string ("91234.5") into units of 1e-8. Digits past the eighth
/// decimal are dropped (marks never carry them).
pub fn parse_e8(text: &str) -> Option<u64> {
    let (whole, frac) = match text.split_once('.') {
        Some((w, f)) => (w, f),
        None => (text, ""),
    };
    if whole.is_empty() && frac.is_empty() {
        return None;
    }
    if !whole.bytes().all(|b| b.is_ascii_digit()) || !frac.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let w: u64 = if whole.is_empty() { 0 } else { whole.parse().ok()? };
    let mut f = frac.as_bytes().iter().take(8).fold(0u64, |acc, d| acc * 10 + (d - b'0') as u64);
    for _ in frac.len().min(8)..8 {
        f *= 10;
    }
    w.checked_mul(E8)?.checked_add(f)
}

fn digits(mut n: u64) -> i32 {
    let mut d = 0;
    while n > 0 {
        d += 1;
        n /= 10;
    }
    d
}

/// A valid perp price at or inside the bound: at most 5 significant figures and at most
/// 6 - szDecimals decimals, integers always allowed. A buy limit rounds down (never pays more), a
/// sell limit rounds up (never takes less).
pub fn valid_price(px_e8: u64, sz_decimals: u32, is_buy: bool) -> u64 {
    let max_decimals = 6i32 - sz_decimals as i32;
    let int_digits = digits(px_e8 / E8);
    let by_sig = if int_digits > 0 {
        5 - int_digits
    } else {
        // 0.000585: three zeros between the point and the first significant digit.
        let leading_zeros = 8 - digits(px_e8 % E8);
        5 + leading_zeros
    };
    let scale = by_sig.min(max_decimals).max(0) as u32;
    let unit = 10u64.pow(8 - scale.min(8));
    let rem = px_e8 % unit;
    if rem == 0 {
        px_e8
    } else if is_buy {
        px_e8 - rem
    } else {
        px_e8 - rem + unit
    }
}

/// Size floored to the lot. `None` when it rounds to zero.
pub fn floor_size(sz_e8: u64, sz_decimals: u32) -> Option<u64> {
    let unit = 10u64.pow(8 - sz_decimals.min(8));
    let f = sz_e8 - sz_e8 % unit;
    (f > 0).then_some(f)
}

/// The IOC limit for a fire: mark plus or minus `slippage_bps`, on the grid, toward the bound.
pub fn fire_limit(mark_e8: u64, is_buy: bool, slippage_bps: u64, sz_decimals: u32) -> u64 {
    let m = mark_e8 as u128;
    let raw = if is_buy {
        m * (10_000 + slippage_bps as u128) / 10_000
    } else {
        (m * (10_000 - slippage_bps as u128)).div_ceil(10_000)
    };
    valid_price(raw as u64, sz_decimals, is_buy)
}

#[cfg(test)]
mod tests {
    use super::*;

    // Throwaway key from the SDK's tests/signing_test.py.
    const SDK_KEY: &str = "0123456789012345678901234567890123456789012345678901234567890123";

    fn key() -> SigningKey {
        SigningKey::from_slice(&hex::decode(SDK_KEY).unwrap()).unwrap()
    }

    fn e8(s: &str) -> u64 {
        parse_e8(s).unwrap()
    }

    fn order(asset: u32, is_buy: bool, px: &str, sz: &str, reduce_only: bool, tif: &str, cloid: Option<&str>) -> Val {
        let mut o = vec![
            ("a", Val::Int(asset as i64)),
            ("b", Val::Bool(is_buy)),
            ("p", s(px)),
            ("s", s(sz)),
            ("r", Val::Bool(reduce_only)),
            ("t", map(vec![("limit", map(vec![("tif", s(tif))]))])),
        ];
        if let Some(c) = cloid {
            o.push(("c", s(c)));
        }
        map(vec![("type", s("order")), ("orders", Val::Arr(vec![map(o)])), ("grouping", s("na"))])
    }

    /// Compares as the G1 tests do: the SDK strips leading zeros from r and s.
    fn expect(sig: &Sig, r: &str, s_: &str, v: u8) {
        let strip = |b: &[u8]| hex::encode(b).trim_start_matches('0').to_string();
        assert_eq!(strip(&sig.r), r.trim_start_matches("0x").trim_start_matches('0'), "r");
        assert_eq!(strip(&sig.s), s_.trim_start_matches("0x").trim_start_matches('0'), "s");
        assert_eq!(sig.v, v, "v");
    }

    #[test]
    fn production_action_hash() {
        // SDK test_phantom_agent_creation_matches_production.
        let a = order(4, true, "1670.1", "0.0147", false, "Ioc", None);
        assert_eq!(
            hex::encode(action_hash(&a, 1_677_777_606_040, None)),
            "0fcbeda5ae3c4950a548021552a4fea2226858c4453571bf3f24ba017eac2908"
        );
    }

    #[test]
    fn sdk_testnet_signatures() {
        let k = key();
        let gtc = order(1, true, "100", "100", false, "Gtc", None);
        expect(&sign_l1(&k, &gtc, 0), "0x82b2ba28e76b3d761093aaded1b1cdad4960b3af30212b343fb2e6cdfa4e3d54", "0x6b53878fc99d26047f4d7e8c90eb98955a109f44209163f52d8dc4278cbbd9f5", 27);
        let cloid = order(1, true, "100", "100", false, "Gtc", Some("0x00000000000000000000000000000001"));
        expect(&sign_l1(&k, &cloid, 0), "0xeba0664bed2676fc4e5a743bf89e5c7501aa6d870bdb9446e122c9466c5cd16d", "0x7f3e74825c9114bc59086f1eebea2928c190fdfbfde144827cb02b85bbe90988", 28);
        let dummy = map(vec![("type", s("dummy")), ("num", Val::Int(100_000_000_000))]);
        expect(&sign_l1(&k, &dummy, 0), "0x542af61ef1f429707e3c76c5293c80d01f74ef853e34b76efffcb57e574f9510", "0x17b8b32f086e8cdede991f1e2c529f5dd5297cbe8128500e00cbaf766204a613", 28);
        let vault: [u8; 20] = hex::decode("1719884eb866cb12b2287399b15f7db5e7d775ea").unwrap().try_into().unwrap();
        expect(&sign_digest(&k, &l1_digest(&dummy, 0, SOURCE, Some(vault))), "0xe281d2fb5c6e25ca01601f878e4d69c965bb598b88fac58e475dd1f5e56c362b", "0x7ddad27e9a238d045c035bc606349d075d5c5cd00a6cd1da23ab5c39d4ef0f60", 27);
        let tpsl = map(vec![
            ("type", s("order")),
            ("orders", Val::Arr(vec![map(vec![
                ("a", Val::Int(1)), ("b", Val::Bool(true)), ("p", s("100")), ("s", s("100")), ("r", Val::Bool(false)),
                ("t", map(vec![("trigger", map(vec![("isMarket", Val::Bool(true)), ("triggerPx", s("103")), ("tpsl", s("sl"))]))])),
            ])])),
            ("grouping", s("na")),
        ]);
        expect(&sign_l1(&k, &tpsl, 0), "0x971c554d917c44e0e1b6cc45d8f9404f32172a9d3b3566262347d0302896a2e4", "0x206257b104788f80450f8e786c329daa589aa0b32ba96948201ae556d5637eac", 28);
    }

    #[test]
    fn mainnet_column_differs_only_by_source() {
        let k = key();
        let gtc = order(1, true, "100", "100", false, "Gtc", None);
        expect(&sign_digest(&k, &l1_digest(&gtc, 0, "a", None)), "0xd65369825a9df5d80099e513cce430311d7d26ddf477f5b3a33d2806b100d78e", "0x2b54116ff64054968aa237c20ca9ff68000f977c93289157748a3162b6ea940e", 28);
    }

    #[test]
    fn sdk_generated_ioc_close_and_cancel() {
        let k = key();
        // The reduce-only IOC close the watcher's fires look like.
        let close = order_action(&Order { asset: 3, is_buy: false, px_e8: e8("91234"), sz_e8: e8("0.00123"), reduce_only: true });
        assert_eq!(hex::encode(action_hash(&close, 1_733_000_000_000, None)), "bd0a5c7298a6321b77ecb76f3ea4567ca99504b63063baceeddd1906b9f8eca7");
        expect(&sign_l1(&k, &close, 1_733_000_000_000), "0x58d2af243c13531c615caa22c59aa5f374a964210c7a5aa0a47d6b71e327bf50", "0x51727d452ee25bd46dd3a6653be617eda0cfd810871d45a283f00cea59864abc", 27);
        let cancel = map(vec![("type", s("cancel")), ("cancels", Val::Arr(vec![map(vec![("a", Val::Int(3)), ("o", Val::Int(123_456_789))])]))]);
        expect(&sign_l1(&k, &cancel, 1_733_000_000_001), "0x788d04e6b1cea307e665cbccf95cfa99ebdf1fc696303d5f14509d025bc87935", "0x782db179a03139fac10d2fb0fa599016f6d466a8bd54add408ef87658a891cbd", 27);
    }

    #[test]
    fn nonce_above_2_pow_32_is_not_truncated() {
        let a = order(1, true, "100", "100", false, "Gtc", None);
        assert_ne!(action_hash(&a, 1_700_000_000_000, None), action_hash(&a, 1_700_000_000_000 + (1 << 32), None));
    }

    #[test]
    fn msgpack_shortest_ints_and_str8() {
        assert_eq!(Val::Int(127).msgpack(), vec![0x7f]);
        assert_eq!(Val::Int(128).msgpack(), vec![0xcc, 0x80]);
        assert_eq!(Val::Int(-33).msgpack(), vec![0xd0, 0xdf]);
        let s32 = "x".repeat(32);
        assert_eq!(&Val::Str(s32).msgpack()[..2], &[0xd9, 32]);
    }

    #[test]
    fn json_is_the_signed_tree() {
        let a = order_action(&Order { asset: 3, is_buy: true, px_e8: e8("95000"), sz_e8: e8("0.0002"), reduce_only: false });
        assert_eq!(a.json(), r#"{"type":"order","orders":[{"a":3,"b":true,"p":"95000","s":"0.0002","r":false,"t":{"limit":{"tif":"Ioc"}}}],"grouping":"na"}"#);
    }

    #[test]
    fn address_of_sdk_key() {
        // eth_account's address for the SDK test key.
        assert_eq!(address_hex(&address(&key())), "0x14791697260e4c9a71f18484c9f997b308e59325");
    }

    // Ported from ios/IonTests/HLWireTests.swift.
    #[test]
    fn wire_strings() {
        assert_eq!(wire(e8("1.50")), "1.5");
        assert_eq!(wire(e8("100")), "100");
        assert_eq!(wire(e8("0.00000001")), "0.00000001");
        assert_eq!(wire(0), "0");
        assert_eq!(wire(e8("91234.000")), "91234");
    }

    #[test]
    fn prices_keep_five_significant_figures() {
        assert_eq!(valid_price(e8("91234.56"), 5, true), e8("91234"));
        assert_eq!(valid_price(e8("91234.56"), 5, false), e8("91235"));
        assert_eq!(valid_price(e8("1670.123"), 4, true), e8("1670.1"));
        assert_eq!(valid_price(e8("123456.7"), 5, true), e8("123456"));
        assert_eq!(valid_price(e8("0.00058512"), 0, true), e8("0.000585"));
        assert_eq!(valid_price(e8("1.2345"), 1, false), e8("1.2345"));
    }

    #[test]
    fn fire_limit_is_bounded_by_slippage() {
        assert_eq!(fire_limit(e8("91234.5"), true, 100, 5), e8("92146"));
        assert_eq!(fire_limit(e8("91234.5"), false, 100, 5), e8("90323"));
        // 5%: 95000 * 1.05 = 99750; 95000 * 0.95 = 90250.
        assert_eq!(fire_limit(e8("95000"), true, 500, 5), e8("99750"));
        assert_eq!(fire_limit(e8("95000"), false, 500, 5), e8("90250"));
    }

    #[test]
    fn sizes_floor_to_the_lot() {
        assert_eq!(floor_size(e8("0.0012345"), 5), Some(e8("0.00123")));
        assert_eq!(floor_size(e8("0.29"), 2), Some(e8("0.29")));
        assert_eq!(floor_size(e8("0.009"), 2), None);
    }

    #[test]
    fn parse_marks() {
        assert_eq!(parse_e8("91234.5"), Some(9_123_450_000_000));
        assert_eq!(parse_e8("0.000585"), Some(58_500));
        assert_eq!(parse_e8("3"), Some(300_000_000));
        assert_eq!(parse_e8("1.123456789"), Some(112_345_678));
        assert_eq!(parse_e8(""), None);
        assert_eq!(parse_e8("-1"), None);
        assert_eq!(parse_e8("1e5"), None);
    }
}
