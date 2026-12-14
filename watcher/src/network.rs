//! The network this image serves, fixed at build time and baked in, so PCR0 commits to it.
//!
//! One cargo feature picks the profile (none: `devnet`; `staging`; `mainnet`), and every
//! network-specific value the enclave uses comes from that one profile: the Hyperliquid host and
//! phantom-agent source, the Solana cluster, the program and MXE key, the coins and the control
//! port. A client that pins an image's PCRs therefore pins its network too; there is no runtime
//! switch to get wrong. Deployment values come from config/networks.json through src/config.rs;
//! the venue and cluster facts below are protocol constants.

/// Hyperliquid's two venues. L1 actions sign the same EIP-712 domain on both ("Exchange", chain
/// 1337); only the phantom agent's `source` differs (hyperliquid-python-sdk
/// `construct_phantom_agent`: "a" if is_mainnet else "b"). A payload signed for one venue recovers
/// to an unrelated address on the other, so it cannot trade there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Hl {
    Testnet,
    Mainnet,
}

impl Hl {
    pub const fn name(self) -> &'static str {
        match self {
            Hl::Testnet => "testnet",
            Hl::Mainnet => "mainnet",
        }
    }

    /// TLS server name and HTTP Host for /info, /exchange and /ws.
    pub const fn host(self) -> &'static str {
        match self {
            Hl::Testnet => "api.hyperliquid-testnet.xyz",
            Hl::Mainnet => "api.hyperliquid.xyz",
        }
    }

    pub const fn source(self) -> &'static str {
        match self {
            Hl::Testnet => "b",
            Hl::Mainnet => "a",
        }
    }

    /// The parent's vsock-proxy port for this host (watcher/host/proxies.sh).
    pub const fn vsock_port(self) -> u32 {
        match self {
            Hl::Testnet => 8443,
            Hl::Mainnet => 8444,
        }
    }
}

/// Solana clusters. The genesis hash names a cluster whatever the RPC host says, so the enclave
/// checks it before reading any account: one program id can exist on both clusters (a deploy with
/// the same keypair), and reading devnet accounts into a mainnet image would fire devnet stops on
/// mainnet.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Solana {
    Devnet,
    Mainnet,
}

impl Solana {
    pub const fn name(self) -> &'static str {
        match self {
            Solana::Devnet => "devnet",
            Solana::Mainnet => "mainnet-beta",
        }
    }

    /// The public RPC. Its answers are only as good as TLS to this name: the enclave never takes
    /// chain data from the relayer.
    pub const fn host(self) -> &'static str {
        match self {
            Solana::Devnet => "api.devnet.solana.com",
            Solana::Mainnet => "api.mainnet-beta.solana.com",
        }
    }

    pub const fn genesis_hash(self) -> &'static str {
        match self {
            Solana::Devnet => "EtWTRABZaYq6iMfeYKouRu166VU2xqa1wcaWoxPkrZBG",
            Solana::Mainnet => "5eykt4UsFv8P8NJdTREpY1vzqKqZKvdpKuc147dw2N9d",
        }
    }

    pub const fn vsock_port(self) -> u32 {
        match self {
            Solana::Devnet => 8899,
            Solana::Mainnet => 8900,
        }
    }
}

/// A coin the program lists, pinned to its index in Config and its Hyperliquid asset id.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CoinPin {
    pub index: u8,
    pub name: &'static str,
    pub hl_asset: u32,
}

pub struct Profile {
    /// "devnet", "staging" or "mainnet" (config/networks.json).
    pub name: &'static str,
    pub hl: Hl,
    pub solana: Solana,
    pub program_id: &'static str,
    pub mxe_x25519: [u8; 32],
    pub cluster_offset: u32,
    /// The relayer's control listener on the parent (127.0.0.1:port), reached through vsock `port`.
    pub control_port: u32,
    pub coins: &'static [CoinPin],
    /// True while the profile's program is not deployed: such an image refuses to run.
    pub placeholder: bool,
}

impl Profile {
    /// The pairings a profile may have. Mainnet signs for Hyperliquid mainnet and reads Solana
    /// mainnet; devnet pairs the two test networks; staging is the no-funds rehearsal of mainnet
    /// (Hyperliquid mainnet marks and asset ids, a Solana devnet program).
    pub const fn pairing_ok(&self) -> bool {
        matches!(
            (self.name.as_bytes(), self.hl, self.solana),
            (b"devnet", Hl::Testnet, Solana::Devnet) | (b"staging", Hl::Mainnet, Solana::Devnet) | (b"mainnet", Hl::Mainnet, Solana::Mainnet)
        )
    }

    pub fn coin(&self, index: u8) -> Option<&CoinPin> {
        self.coins.iter().find(|c| c.index == index)
    }
}
