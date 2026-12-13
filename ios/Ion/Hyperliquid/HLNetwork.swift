import Foundation

/// Hyperliquid testnet, and nothing else.
///
/// There is no mainnet value anywhere in this app on purpose: the build plan keeps Ion on testnet
/// until the security review is done, so the safe way to make mainnet unreachable is to never
/// write its constants down. Three of these values are signing inputs, not labels: `source` and
/// `hyperliquidChain` name the venue inside the signed bytes, and a payload signed with the
/// mainnet values is a valid instruction against real money.
enum HLNetwork {
    static let infoURL = URL(string: "https://api.hyperliquid-testnet.xyz/info")!
    static let exchangeURL = URL(string: "https://api.hyperliquid-testnet.xyz/exchange")!
    static let webSocketURL = URL(string: "wss://api.hyperliquid-testnet.xyz/ws")!
    static let appURL = URL(string: "https://app.hyperliquid-testnet.xyz")!

    /// Phantom agent source for L1 actions: "b" is testnet ("a" is mainnet).
    static let source = "b"
    /// Inside every user-signed action.
    static let hyperliquidChain = "Testnet"
    /// The chain id a user-signed action declares it was signed on. The SDK hardcodes 0x66eee
    /// (Arbitrum Sepolia, 421614); it is not what selects the venue.
    static let signatureChainId: UInt64 = 421_614
    static let signatureChainIdHex = "0x66eee"
}
