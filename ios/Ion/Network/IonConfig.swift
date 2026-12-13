import Foundation

/// Fixed addresses and keys for devnet and Hyperliquid testnet. Every key the phone encrypts to is
/// pinned here, never taken from a server: a relayer that could hand out the MXE key could read
/// every stop.
enum IonConfig {
    /// The G2 relayer API (on the AWS host, reached through `ssh -L 8787:127.0.0.1:8787`).
    static var relayerURL: URL { url(arg: "-ionRelayer", fallback: "http://127.0.0.1:8787") }
    /// The Shield bridge (`ios/bridge/run.sh`, test only).
    static var shieldBridgeURL: URL { url(arg: "-ionShieldBridge", fallback: "http://127.0.0.1:8788") }
    /// Public devnet RPC for reading chain state the relayer must not be trusted to report.
    static let solanaRPC = URL(string: "https://api.devnet.solana.com")!

    private static func url(arg: String, fallback: String) -> URL {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: arg), i + 1 < args.count, let u = URL(string: args[i + 1]) { return u }
        return URL(string: fallback)!
    }

    enum Stops {
        /// program/deploy.json
        static let programId = "BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU"
        static let configPDA = "TQimkgykA2z8Z2VvZnQ5Z28KTzDna48bdwcb1ybcP4m"
        static let mxeX25519 = "d22d581b2b17fa2108f0a24b158610e79b0e29e2a13db9bda3c4e060d9d3587e"
        /// `Config.coins` order: a stop names its coin by this index.
        static let coinIndex: [String: UInt8] = ["BTC": 0, "ETH": 1, "SOL": 2, "HYPE": 3]
        /// Config layout (docs/g2-design.md): discriminator 8, admin 32, operator 32, bump 1.
        static let configWatcherKeyOffset = 73
        static let configWatcherEpochOffset = 105
        /// Stop layout: status at 24, master_nonce (u128) at 26, sealed_epoch at 298.
        static let stopStatusOffset = 24
        static let stopMasterNonceOffset = 26
        static let stopSealedEpochOffset = 298
        /// Stop.status values (program/programs/ion/src/lib.rs STOP_PENDING, STOP_LIVE, STOP_FIRED).
        static let statusPending: UInt8 = 0
        static let statusLive: UInt8 = 1
        static let statusFired: UInt8 = 2
    }

    enum Shield {
        /// shield/README.md, shield/evidence/standin-pool.json
        static let programId = "CGARbtNupMSdeCGT1qvULvRcaxmRqZPikhY9H6y6MHDY"
        static let pool = "BABEvc6k9nAGmKdfbSLk4kbajaCTnZKDd4n9GetcwLvf"
        static let mint = "6xrXy8HFMpp4ELfUidCjEASNcbGxLDBu5EBeBAUedLSR"
        static let inbox = "D1gPfBfGYgEgY6NAfmHxbGK1LDQieePHGR73YyCrxz6d"
        /// `getMXEPublicKey` for the Shield program on cluster 456, read 2026-12-13.
        static let mxeX25519 = "b6a40611f51244451cc40368d6c2bcbc4a8101f73a8f0105e5a53e72f9626f06"
        /// Funding set sizes in USDC (Pool.sizes).
        static let sizes: [Decimal] = [100, 1_000, 10_000]
        static let usdcDecimals = 6
    }

    enum Solana {
        static let computeBudgetProgram = "ComputeBudget111111111111111111111111111111"
        static let tokenProgram = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
        static let associatedTokenProgram = "ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"
    }
}
