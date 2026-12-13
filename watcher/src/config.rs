//! Values baked into the enclave image, so PCR0 commits to them (docs/g2-design.md, Watcher).
//! Generated from program/deploy.json by `scripts/bake-config.sh`; do not edit by hand.

/// False: these are the deployed program's values.
pub const PLACEHOLDER: bool = false;
/// The `ion` program on Solana devnet.
pub const PROGRAM_ID: &str = "8qeUMZUUuYKNR3jEZRBf8EzgjzMiCxkupx2Ps6UNAHTU";
/// The MXE's X25519 public key (cluster offset 456).
pub const MXE_X25519: [u8; 32] = [0xa5, 0x8b, 0xb6, 0xde, 0x5f, 0x19, 0xe3, 0xbc, 0x3d, 0x23, 0x94, 0xdb, 0x6e, 0xc0, 0x93, 0x60, 0x26, 0x9e, 0xb5, 0x28, 0xbe, 0x58, 0x40, 0xc2, 0x28, 0xa7, 0x21, 0x03, 0x3b, 0xa6, 0x63, 0x1f];
pub const CLUSTER_OFFSET: u32 = 456;
