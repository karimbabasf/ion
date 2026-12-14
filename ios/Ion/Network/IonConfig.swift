import Foundation

/// Values the phone uses to reach Ion's servers and read Solana. Per-network values come from
/// NetworkProfile (IonNetwork.swift); what is left here is the same on every network (program
/// account layouts, Solana's own programs). Every key the phone encrypts to is pinned in the
/// profile, never taken from a server: a relayer that could hand out the MXE key could read every
/// stop.
enum IonConfig {
    /// The G2 relayer API for this network (`-ionRelayer` overrides it in UI tests).
    static var relayerURL: URL { url(arg: "-ionRelayer", fallback: NetworkProfile.current.stops.relayer) }
    /// The Shield bridge (test only); nil on a network that has none, whatever the arguments say.
    static var shieldBridgeURL: URL? {
        NetworkProfile.current.shield.bridge.map { url(arg: "-ionShieldBridge", fallback: $0) }
    }
    /// Public RPC of this network's Solana cluster.
    static var solanaRPC: URL { NetworkProfile.current.solanaRPC }

    private static func url(arg: String, fallback: URL) -> URL {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: arg), i + 1 < args.count, let u = URL(string: args[i + 1]) { return u }
        return fallback
    }

    enum Stops {
        /// `Config.coins` order (networks.json `coins`, the same on every network): a stop names
        /// its coin by this index.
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

    enum Solana {
        static let computeBudgetProgram = "ComputeBudget111111111111111111111111111111"
        static let tokenProgram = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
        static let associatedTokenProgram = "ATokenGPvbdGVxr1b2hvZbsiqW5xWH25efTNsLJA8knL"
    }
}
