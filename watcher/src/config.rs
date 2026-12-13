//! Values baked into the enclave image, so PCR0 commits to them (docs/g2-design.md, Watcher).
//! Generated from program/deploy.json by `scripts/bake-config.sh`; do not edit by hand.

/// False: these are the deployed program's values.
pub const PLACEHOLDER: bool = false;
/// The `ion` program on Solana devnet.
pub const PROGRAM_ID: &str = "BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU";
/// The MXE's X25519 public key (cluster offset 456).
pub const MXE_X25519: [u8; 32] = [0xd2, 0x2d, 0x58, 0x1b, 0x2b, 0x17, 0xfa, 0x21, 0x08, 0xf0, 0xa2, 0x4b, 0x15, 0x86, 0x10, 0xe7, 0x9b, 0x0e, 0x29, 0xe2, 0xa1, 0x3d, 0xb9, 0xbd, 0xa3, 0xc4, 0xe0, 0x60, 0xd9, 0xd3, 0x58, 0x7e];
pub const CLUSTER_OFFSET: u32 = 456;
