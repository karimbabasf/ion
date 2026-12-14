import Foundation

struct Market: Identifiable, Hashable, Sendable {
    let name: String
    /// Position in the venue's universe: the asset id an order carries.
    let index: Int
    let szDecimals: Int
    let maxLeverage: Int
    var id: String { name }

    /// The markets people trade most, listed first in every market list.
    static let pinned = ["BTC", "ETH", "SOL", "HYPE"]
}

extension [Market] {
    /// The pinned majors first, then the rest by name; only names containing `query` when it is set.
    func pickerRows(matching query: String) -> [Market] {
        let filtered = query.isEmpty ? self : filter { $0.name.localizedCaseInsensitiveContains(query) }
        let pinned = Market.pinned.compactMap { name in filtered.first { $0.name == name } }
        let rest = filtered.filter { !Market.pinned.contains($0.name) }.sorted { $0.name < $1.name }
        return pinned + rest
    }
}

struct Position: Identifiable, Hashable, Sendable {
    let coin: String
    /// Signed: positive is long.
    let size: Decimal
    let entryPx: Decimal
    let positionValue: Decimal
    let unrealizedPnl: Decimal
    let liquidationPx: Decimal?
    let leverage: Int
    let isCross: Bool
    var id: String { coin }
    var isLong: Bool { size > 0 }
}

struct OpenOrder: Identifiable, Hashable, Sendable {
    let coin: String
    let isBuy: Bool
    let limitPx: Decimal
    let size: Decimal
    let oid: Int64
    var id: Int64 { oid }
}

struct AccountSummary: Hashable, Sendable {
    let accountValue: Decimal
    let withdrawable: Decimal
    let marginUsed: Decimal
}

/// Live context for one perp, from the activeAssetCtx feed.
struct AssetContext: Hashable, Sendable {
    let markPx: Decimal
    let prevDayPx: Decimal?
    /// Hourly funding rate as a fraction.
    let funding: Decimal?
    /// In coins.
    let openInterest: Decimal?
    let dayNotionalVolume: Decimal?
}

/// One candle from candleSnapshot. `start` is the candle's open time.
struct Candle: Hashable, Sendable {
    let start: Date
    let open: Decimal
    let high: Decimal
    let low: Decimal
    let close: Decimal
}

struct LeverageSetting: Hashable, Sendable {
    let value: Int
    let isCross: Bool
}

/// What the venue said about one action.
enum ExchangeOutcome: Equatable, Sendable {
    case filled(size: String, avgPx: String, oid: Int64)
    case resting(oid: Int64)
    /// A non-order action the venue accepted (leverage, cancel, approveAgent).
    case accepted
    case rejected(String)
}

struct OrderReceipt: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case market = "Market", limit = "Limit", close = "Close", cancel = "Cancel", leverage = "Leverage" }

    let id = UUID()
    let kind: Kind
    let coin: String
    let isBuy: Bool
    let outcome: Result<ExchangeOutcome, ReceiptError>
    /// Tap to venue answer, milliseconds.
    let latencyMs: Int
    let at: Date
}

/// Failures before or around the venue's answer.
struct ReceiptError: Error, Equatable, Sendable {
    let message: String
    /// True when the order may have reached the venue (no answer, socket dropped mid-flight).
    let ambiguous: Bool
}
