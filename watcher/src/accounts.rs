//! Borsh layouts of the `ion` program accounts the watcher reads (docs/g2-design.md, Accounts).
//! Offsets include Anchor's 8-byte discriminator.

use sha2::{Digest, Sha256};

pub fn discriminator(name: &str) -> [u8; 8] {
    Sha256::digest(format!("account:{name}").as_bytes())[..8].try_into().unwrap()
}

fn u32le(d: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(d[at..at + 4].try_into().unwrap())
}
fn u128le(d: &[u8], at: usize) -> u128 {
    u128::from_le_bytes(d[at..at + 16].try_into().unwrap())
}
fn b32(d: &[u8], at: usize) -> [u8; 32] {
    d[at..at + 32].try_into().unwrap()
}

pub const STOP_LEN: usize = 391;
pub const STOP_LIVE: u8 = 1;

/// The parts of a Stop the watcher uses. The master copy (Enc<Mxe>) is not ours to read.
#[derive(Clone, Debug, PartialEq)]
pub struct StopAccount {
    pub id: [u8; 16],
    pub status: u8,
    pub sealed_epoch: u32,
    pub sealed_nonce: u128,
    pub sealed_index: u8,
    pub sealed: [[u8; 32]; 2],
    /// Solana clock (unix seconds) when add_stop ran.
    pub created_at: i64,
}

pub fn parse_stop(d: &[u8]) -> Option<StopAccount> {
    if d.len() != STOP_LEN || d[..8] != discriminator("Stop") {
        return None;
    }
    Some(StopAccount {
        id: d[8..24].try_into().unwrap(),
        status: d[24],
        sealed_epoch: u32le(d, 298),
        sealed_nonce: u128le(d, 302),
        sealed_index: d[318],
        sealed: [b32(d, 319), b32(d, 351)],
        created_at: i64::from_le_bytes(d[383..391].try_into().unwrap()),
    })
}

#[derive(Clone, Debug, PartialEq)]
pub struct Coin {
    /// Hyperliquid coin name ("BTC"), from the zero-padded 8-byte field.
    pub name: String,
    pub hl_asset: u32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct ConfigAccount {
    pub watcher_x25519: [u8; 32],
    pub watcher_epoch: u32,
    pub coins: Vec<Coin>,
}

// admin 8, operator 40, bump 72, watcher_x25519 73, watcher_epoch 105, attestation_sha256 109,
// pcr0 141, set_at 189, nonce_counter 197, coins 213 (4 x 52), n_coins 421, live_stops 422.
const CONFIG_MIN_LEN: usize = 426;

pub fn parse_config(d: &[u8]) -> Option<ConfigAccount> {
    if d.len() < CONFIG_MIN_LEN || d[..8] != discriminator("Config") {
        return None;
    }
    let n = d[421] as usize;
    if n > 4 {
        return None;
    }
    let coins = (0..n)
        .map(|i| {
            let at = 213 + 52 * i;
            let raw = &d[at..at + 8];
            let end = raw.iter().position(|&b| b == 0).unwrap_or(8);
            let name = std::str::from_utf8(&raw[..end]).ok()?.to_string();
            (!name.is_empty() && name.bytes().all(|b| b.is_ascii_graphic())).then_some(Coin { name, hl_asset: u32le(d, at + 8) })
        })
        .collect::<Option<Vec<_>>>()?;
    Some(ConfigAccount { watcher_x25519: b32(d, 73), watcher_epoch: u32le(d, 105), coins })
}

pub const SECRET_EMPTY: u8 = 0;
pub const SECRET_STORED: u8 = 2;

#[derive(Clone, Debug, PartialEq)]
pub struct SecretAccount {
    pub status: u8,
    pub sealed_epoch: u32,
    pub sealed_nonce: u128,
    pub sealed: [[u8; 32]; 2],
}

// status 8, master_nonce 9, master 25..89, sealed_epoch 89, sealed_nonce 93, sealed 109..173.
const SECRET_MIN_LEN: usize = 173;

pub fn parse_secret(d: &[u8]) -> Option<SecretAccount> {
    if d.len() < SECRET_MIN_LEN || d[..8] != discriminator("Secret") {
        return None;
    }
    Some(SecretAccount { status: d[8], sealed_epoch: u32le(d, 89), sealed_nonce: u128le(d, 93), sealed: [b32(d, 109), b32(d, 141)] })
}

/// Test and tool helpers that write the same layouts.
pub mod build {
    use super::*;

    pub fn stop(id: [u8; 16], status: u8, epoch: u32, nonce: u128, index: u8, sealed: [[u8; 32]; 2]) -> Vec<u8> {
        stop_created(id, status, epoch, nonce, index, sealed, 0)
    }

    pub fn stop_created(id: [u8; 16], status: u8, epoch: u32, nonce: u128, index: u8, sealed: [[u8; 32]; 2], created_at: i64) -> Vec<u8> {
        let mut d = vec![0u8; STOP_LEN];
        d[..8].copy_from_slice(&discriminator("Stop"));
        d[8..24].copy_from_slice(&id);
        d[24] = status;
        d[298..302].copy_from_slice(&epoch.to_le_bytes());
        d[302..318].copy_from_slice(&nonce.to_le_bytes());
        d[318] = index;
        d[319..351].copy_from_slice(&sealed[0]);
        d[351..383].copy_from_slice(&sealed[1]);
        d[383..391].copy_from_slice(&created_at.to_le_bytes());
        d
    }

    pub fn config(watcher: [u8; 32], epoch: u32, coins: &[(&str, u32)]) -> Vec<u8> {
        let mut d = vec![0u8; CONFIG_MIN_LEN];
        d[..8].copy_from_slice(&discriminator("Config"));
        d[73..105].copy_from_slice(&watcher);
        d[105..109].copy_from_slice(&epoch.to_le_bytes());
        for (i, (name, asset)) in coins.iter().enumerate() {
            let at = 213 + 52 * i;
            d[at..at + name.len()].copy_from_slice(name.as_bytes());
            d[at + 8..at + 12].copy_from_slice(&asset.to_le_bytes());
        }
        d[421] = coins.len() as u8;
        d
    }

    pub fn secret(status: u8, epoch: u32, nonce: u128, sealed: [[u8; 32]; 2]) -> Vec<u8> {
        let mut d = vec![0u8; SECRET_MIN_LEN];
        d[..8].copy_from_slice(&discriminator("Secret"));
        d[8] = status;
        d[89..93].copy_from_slice(&epoch.to_le_bytes());
        d[93..109].copy_from_slice(&nonce.to_le_bytes());
        d[109..141].copy_from_slice(&sealed[0]);
        d[141..173].copy_from_slice(&sealed[1]);
        d
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layouts_round_trip() {
        let s = build::stop([1; 16], 1, 7, 99, 4, [[2; 32], [3; 32]]);
        assert_eq!(parse_stop(&s), Some(StopAccount { id: [1; 16], status: 1, sealed_epoch: 7, sealed_nonce: 99, sealed_index: 4, sealed: [[2; 32], [3; 32]], created_at: 0 }));
        let s = build::stop_created([1; 16], 1, 7, 99, 4, [[2; 32], [3; 32]], 1_797_200_000);
        assert_eq!(parse_stop(&s).unwrap().created_at, 1_797_200_000, "the last 8 bytes, i64 little-endian");
        let c = build::config([4; 32], 3, &[("BTC", 3), ("ETH", 4)]);
        let pc = parse_config(&c).unwrap();
        assert_eq!(pc.watcher_epoch, 3);
        assert_eq!(pc.coins, vec![Coin { name: "BTC".into(), hl_asset: 3 }, Coin { name: "ETH".into(), hl_asset: 4 }]);
        let sec = build::secret(2, 5, 11, [[6; 32], [7; 32]]);
        assert_eq!(parse_secret(&sec).unwrap().sealed_epoch, 5);
    }

    #[test]
    fn wrong_discriminator_or_size_is_ignored() {
        let mut s = build::stop([1; 16], 1, 7, 99, 0, [[2; 32], [3; 32]]);
        s[0] ^= 1;
        assert!(parse_stop(&s).is_none());
        assert!(parse_stop(&build::stop([1; 16], 1, 7, 99, 0, [[2; 32], [3; 32]])[..390]).is_none());
        let mut c = build::config([4; 32], 3, &[("BTC", 3)]);
        c[421] = 5;
        assert!(parse_config(&c).is_none());
    }
}
