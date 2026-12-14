import Foundation

enum TimeInForce: String, Sendable {
    /// Immediate or cancel: what a "market" order is on Hyperliquid.
    case ioc = "Ioc"
    /// Good til cancelled: a resting limit order.
    case gtc = "Gtc"
}

/// Action builders. Key order is the documented one and is part of the hash; numbers that carry
/// decimals arrive as wire strings from HLWire.
enum HLActions {
    struct Order: Sendable {
        let asset: Int
        let isBuy: Bool
        let price: Decimal
        let size: Decimal
        let reduceOnly: Bool
        let tif: TimeInForce
        var cloid: String? = nil
        /// A native trigger order (the public disaster stop). Replaces the limit tif on the wire.
        var trigger: Trigger? = nil
    }

    struct Trigger: Sendable {
        let triggerPx: Decimal
        let isMarket: Bool
        /// "sl" or "tp".
        let tpsl: String
    }

    static func order(_ orders: [Order]) -> MsgValue {
        let wire: [MsgValue] = orders.map { o in
            var entries: [MsgValue.Entry] = [
                .init(key: "a", value: .int(Int64(o.asset))),
                .init(key: "b", value: .bool(o.isBuy)),
                .init(key: "p", value: .string(HLWire.string(o.price))),
                .init(key: "s", value: .string(HLWire.string(o.size))),
                .init(key: "r", value: .bool(o.reduceOnly)),
                .init(key: "t", value: o.trigger.map { t in
                    // SDK key order: isMarket, triggerPx, tpsl.
                    .object(["trigger": .object(["isMarket": .bool(t.isMarket), "triggerPx": .string(HLWire.string(t.triggerPx)), "tpsl": .string(t.tpsl)])])
                } ?? .object(["limit": .object(["tif": .string(o.tif.rawValue)])])),
            ]
            // Present only when set: an unexpected key changes the hash.
            if let cloid = o.cloid { entries.append(.init(key: "c", value: .string(cloid))) }
            return .map(entries)
        }
        return .object(["type": .string("order"), "orders": .array(wire), "grouping": .string("na")])
    }

    static func cancel(asset: Int, oid: Int64) -> MsgValue {
        .object([
            "type": .string("cancel"),
            "cancels": .array([.object(["a": .int(Int64(asset)), "o": .int(oid)])]),
        ])
    }

    static func updateLeverage(asset: Int, isCross: Bool, leverage: Int) -> MsgValue {
        .object([
            "type": .string("updateLeverage"),
            "asset": .int(Int64(asset)),
            "isCross": .bool(isCross),
            "leverage": .int(Int64(leverage)),
        ])
    }

    /// The posted half of approveAgent. Its EIP-712 twin is HLSigner.approveAgentDigest; both read
    /// the same values so the signed message and the posted action cannot disagree.
    static func approveAgent(agentAddress: String, agentName: String, nonce: Int64, venue: HLNetwork = .current) -> MsgValue {
        .object([
            "type": .string("approveAgent"),
            "hyperliquidChain": .string(venue.chain),
            "signatureChainId": .string(venue.signatureChainIdHex),
            "agentAddress": .string(agentAddress.lowercased()),
            "agentName": .string(agentName),
            "nonce": .int(nonce),
        ])
    }

    /// The posted half of usdSend; HLSigner.usdSendDigest is its EIP-712 twin.
    static func usdSend(destination: String, amount: String, time: Int64, venue: HLNetwork = .current) -> MsgValue {
        .object([
            "type": .string("usdSend"),
            "hyperliquidChain": .string(venue.chain),
            "signatureChainId": .string(venue.signatureChainIdHex),
            "destination": .string(destination.lowercased()),
            "amount": .string(amount),
            "time": .int(time),
        ])
    }

    /// The body for POST /exchange, or the payload of a WebSocket post.
    static func exchangePayload(action: MsgValue, nonce: Int64, signature: EVMSignature) -> MsgValue {
        .object(["action": action, "nonce": .int(nonce), "signature": signature.wire])
    }
}
