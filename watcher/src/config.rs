//! Values baked into the enclave image, so PCR0 commits to them (docs/g2-design.md, Watcher).
//! Generated from program/deploy.json by `scripts/bake-config.sh`; do not edit by hand.

/// True until the program agent's deploy.json exists: the image then points at the G0 spike
/// program (for transport tests only) and a throwaway MXE key, and must never be published.
pub const PLACEHOLDER: bool = true;
/// The `ion` program on Solana devnet.
pub const PROGRAM_ID: &str = "EFuet5qSmYeuJbxhxmC4eeurGwRVeT3wMR1QkSCaat1j";
/// The MXE's X25519 public key (cluster offset 456).
pub const MXE_X25519: [u8; 32] = [9u8; 32];
pub const CLUSTER_OFFSET: u32 = 456;
