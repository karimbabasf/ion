#if DEBUG
import Foundation

/// Sample rows for screenshots of a funded account, priced off the live mids so entry, mark and
/// PnL agree. DEBUG builds only, and only with the `-ionFixtures` launch argument.
@MainActor
enum ScreenshotFixtures {
    static let isOn = ProcessInfo.processInfo.arguments.contains("-ionFixtures")
    /// The first mid seen per coin: entries stay put while the mark moves.
    private static var anchors: [String: Decimal] = [:]

    private static func anchor(_ coin: String, _ mids: [String: Decimal]) -> Decimal? {
        if let fixed = anchors[coin] { return fixed }
        guard let mid = mids[coin] else { return nil }
        anchors[coin] = mid
        return mid
    }

    static let account = AccountSummary(accountValue: 1_250.40, withdrawable: 1_020.15, marginUsed: 230.25)

    static func positions(mids: [String: Decimal]) -> [Position] {
        var out: [Position] = []
        if let btc = anchor("BTC", mids), let mark = mids["BTC"] {
            out.append(position("BTC", size: Decimal(string: "0.0124")!, entry: round(btc * Decimal(string: "0.988")!), mark: mark, leverage: 10, cross: true))
        }
        if let eth = anchor("ETH", mids), let mark = mids["ETH"] {
            out.append(position("ETH", size: Decimal(string: "-0.42")!, entry: round(eth * Decimal(string: "0.994")!), mark: mark, leverage: 5, cross: false))
        }
        return out
    }

    static func orders(mids: [String: Decimal]) -> [OpenOrder] {
        guard let sol = anchor("SOL", mids) else { return [] }
        return [OpenOrder(coin: "SOL", isBuy: true, limitPx: round(sol * Decimal(string: "0.95")!, scale: 2), size: Decimal(string: "2.5")!, oid: 1)]
    }

    /// A hidden stop on the BTC sample, 2% under its entry, still sealing.
    static func stops(mids: [String: Decimal]) -> [HiddenStop] {
        guard let btc = positions(mids: mids).first(where: { $0.coin == "BTC" }) else { return [] }
        return [HiddenStop(id: "fixture-btc-stop", account: TradingAccount.main.tag, coin: "BTC", positionIsLong: true, kind: .stopLoss,
                           trigger: round(btc.entryPx * Decimal(string: "0.98")!), size: btc.size, cancelKey: "0", phase: .sealing,
                           note: nil, disasterOid: nil, createdAt: .now)]
    }

    private static func position(_ coin: String, size: Decimal, entry: Decimal, mark: Decimal, leverage: Int, cross: Bool) -> Position {
        let margin = Decimal(1) / Decimal(leverage) * Decimal(string: "0.9")!
        let liq = size > 0 ? entry * (1 - margin) : entry * (1 + margin)
        return Position(coin: coin, size: size, entryPx: entry, positionValue: abs(size) * mark, unrealizedPnl: size * (mark - entry),
                        liquidationPx: round(liq), leverage: leverage, isCross: cross)
    }

    private static func round(_ d: Decimal, scale: Int = 0) -> Decimal { HLWire.round(d, scale: scale, mode: .plain) }
}
#endif
