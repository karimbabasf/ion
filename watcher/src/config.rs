//! Values baked into the enclave image, so PCR0 commits to them (docs/g2-design.md, Watcher).
//! Generated from config/networks.json by `scripts/bake-config.sh`; do not edit by hand.
//! One cargo feature selects the profile an image serves: none for devnet, `staging`, `mainnet`.

use crate::network::{CoinPin, Hl, Profile, Solana};

pub const DEVNET: Profile = Profile {
    name: "devnet",
    hl: Hl::Testnet,
    solana: Solana::Devnet,
    program_id: "BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU",
    mxe_x25519: [0xd2, 0x2d, 0x58, 0x1b, 0x2b, 0x17, 0xfa, 0x21, 0x08, 0xf0, 0xa2, 0x4b, 0x15, 0x86, 0x10, 0xe7, 0x9b, 0x0e, 0x29, 0xe2, 0xa1, 0x3d, 0xb9, 0xbd, 0xa3, 0xc4, 0xe0, 0x60, 0xd9, 0xd3, 0x58, 0x7e],
    cluster_offset: 456,
    control_port: 7000,
    coins: &[
        CoinPin { index: 0, name: "BTC", hl_asset: 3 },
        CoinPin { index: 1, name: "ETH", hl_asset: 4 },
        CoinPin { index: 2, name: "SOL", hl_asset: 0 },
        CoinPin { index: 3, name: "HYPE", hl_asset: 135 },
    ],
    placeholder: false,
};

pub const STAGING: Profile = Profile {
    name: "staging",
    hl: Hl::Mainnet,
    solana: Solana::Devnet,
    program_id: "BQFxp88SSkbkTQUAL1yvRrga7Eg9FhcCsjjibiWUC27N",
    mxe_x25519: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
    cluster_offset: 456,
    control_port: 7001,
    coins: &[
        CoinPin { index: 0, name: "BTC", hl_asset: 0 },
        CoinPin { index: 1, name: "ETH", hl_asset: 1 },
        CoinPin { index: 2, name: "SOL", hl_asset: 5 },
        CoinPin { index: 3, name: "HYPE", hl_asset: 159 },
    ],
    placeholder: true,
};

pub const MAINNET: Profile = Profile {
    name: "mainnet",
    hl: Hl::Mainnet,
    solana: Solana::Mainnet,
    program_id: "ASBMKAvf1TUFLTGYreLryBrcr2irVg582y2hqNy2xGtn",
    mxe_x25519: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
    cluster_offset: 2026,
    control_port: 7002,
    coins: &[
        CoinPin { index: 0, name: "BTC", hl_asset: 0 },
        CoinPin { index: 1, name: "ETH", hl_asset: 1 },
        CoinPin { index: 2, name: "SOL", hl_asset: 5 },
        CoinPin { index: 3, name: "HYPE", hl_asset: 159 },
    ],
    placeholder: true,
};

#[cfg(all(feature = "staging", feature = "mainnet"))]
compile_error!("one network per image: features `staging` and `mainnet` exclude each other");

#[cfg(feature = "mainnet")]
pub const ACTIVE: &Profile = &MAINNET;
#[cfg(all(feature = "staging", not(feature = "mainnet")))]
pub const ACTIVE: &Profile = &STAGING;
#[cfg(not(any(feature = "staging", feature = "mainnet")))]
pub const ACTIVE: &Profile = &DEVNET;

// A profile that pairs a Hyperliquid venue with the wrong Solana cluster does not compile.
const _: () = assert!(DEVNET.pairing_ok() && STAGING.pairing_ok() && MAINNET.pairing_ok());

pub const PLACEHOLDER: bool = ACTIVE.placeholder;
pub const PROGRAM_ID: &str = ACTIVE.program_id;
pub const MXE_X25519: [u8; 32] = ACTIVE.mxe_x25519;
pub const CLUSTER_OFFSET: u32 = ACTIVE.cluster_offset;
