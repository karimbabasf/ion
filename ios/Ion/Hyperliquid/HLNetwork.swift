import Foundation

/// One Hyperliquid venue: its hosts and the three values that name it inside signed bytes.
///
/// `source`, `chain` and `signatureChainId` are signing inputs, not labels: a payload signed with
/// mainnet's values is a valid instruction against real money. The values for each network live in
/// NetworkProfile (Network/IonNetwork.swift); the app reads `current`, fixed for the process.
struct HLNetwork: Sendable, Equatable {
    /// REST host; the WebSocket is the same host at /ws.
    let api: URL
    /// The venue's web app, for funding.
    let app: URL
    /// Phantom agent source for L1 actions: "a" on mainnet, "b" on testnet.
    let source: String
    /// `hyperliquidChain` inside every user-signed action: "Mainnet" or "Testnet".
    let chain: String
    /// The chain id a user-signed action declares, in its EIP-712 domain and as the posted
    /// `signatureChainId` (networks.json `hl_signature_chain_id`).
    let signatureChainId: UInt64

    static var current: HLNetwork { NetworkProfile.current.hyperliquid }
    static var testnet: HLNetwork { NetworkProfile.testnet.hyperliquid }
    static var mainnet: HLNetwork { NetworkProfile.mainnet.hyperliquid }

    var infoURL: URL { api.appending(path: "info") }
    var exchangeURL: URL { api.appending(path: "exchange") }
    var webSocketURL: URL {
        var parts = URLComponents(url: api, resolvingAgainstBaseURL: false)!
        parts.scheme = "wss"
        parts.path = "/ws"
        return parts.url!
    }
    var signatureChainIdHex: String { "0x" + String(signatureChainId, radix: 16) }
}
