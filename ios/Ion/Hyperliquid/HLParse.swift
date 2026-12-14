import Foundation

/// JSON from the venue into Sendable models. Unknown or missing fields degrade to nil instead of
/// crashing: the feed is the venue's, not ours.
enum HLParse {
    static func decimal(_ any: Any?) -> Decimal? {
        if let s = any as? String { return Decimal(string: s, locale: HLWire.posix) }
        if let n = any as? NSNumber { return n.decimalValue }
        return nil
    }

    static func int64(_ any: Any?) -> Int64? {
        if let n = any as? NSNumber { return n.int64Value }
        if let s = any as? String { return Int64(s) }
        return nil
    }

    /// Response of POST /exchange, or the payload of a WebSocket post reply.
    static func exchange(_ any: Any?) -> ExchangeOutcome {
        guard let obj = any as? [String: Any] else {
            return .rejected((any as? String) ?? "Unreadable answer from Hyperliquid.")
        }
        guard obj["status"] as? String == "ok" else {
            return .rejected((obj["response"] as? String) ?? "Hyperliquid refused the request.")
        }
        guard let response = obj["response"] as? [String: Any],
              let data = response["data"] as? [String: Any],
              let statuses = data["statuses"] as? [Any], let first = statuses.first
        else { return .accepted }

        if let s = first as? String { return s == "success" ? .accepted : .rejected(s) }
        guard let status = first as? [String: Any] else { return .accepted }
        if let error = status["error"] as? String { return .rejected(error) }
        if let filled = status["filled"] as? [String: Any] {
            return .filled(size: filled["totalSz"] as? String ?? "?", avgPx: filled["avgPx"] as? String ?? "?", oid: int64(filled["oid"]) ?? 0)
        }
        if let resting = status["resting"] as? [String: Any] {
            return .resting(oid: int64(resting["oid"]) ?? 0)
        }
        return .accepted
    }

    static func markets(_ any: Any?) -> [Market] {
        guard let obj = any as? [String: Any], let universe = obj["universe"] as? [[String: Any]] else { return [] }
        return universe.enumerated().compactMap { index, item in
            guard let name = item["name"] as? String else { return nil }
            // Delisted markets stay in the universe (their index is still the asset id) but cannot trade.
            if item["isDelisted"] as? Bool == true { return nil }
            return Market(name: name, index: index,
                          szDecimals: (item["szDecimals"] as? NSNumber)?.intValue ?? 0,
                          maxLeverage: (item["maxLeverage"] as? NSNumber)?.intValue ?? 1)
        }
    }

    /// metaAndAssetCtxs: [meta, [ctx...]] with ctx positional over the universe.
    static func previousDayPrices(_ any: Any?) -> (markets: [Market], prevDay: [String: Decimal]) {
        guard let pair = any as? [Any], pair.count == 2, let ctxs = pair[1] as? [[String: Any]] else { return ([], [:]) }
        let meta = pair[0] as? [String: Any]
        let universe = meta?["universe"] as? [[String: Any]] ?? []
        var prev: [String: Decimal] = [:]
        for (i, ctx) in ctxs.enumerated() where i < universe.count {
            if let name = universe[i]["name"] as? String, let px = decimal(ctx["prevDayPx"]) { prev[name] = px }
        }
        return (markets(meta), prev)
    }

    static func clearinghouse(_ any: Any?) -> (AccountSummary, [Position])? {
        guard let state = any as? [String: Any] else { return nil }
        let margin = state["marginSummary"] as? [String: Any]
        let summary = AccountSummary(
            accountValue: decimal(margin?["accountValue"]) ?? 0,
            withdrawable: decimal(state["withdrawable"]) ?? 0,
            marginUsed: decimal(margin?["totalMarginUsed"]) ?? 0)
        let positions: [Position] = (state["assetPositions"] as? [[String: Any]] ?? []).compactMap { wrapper in
            guard let p = wrapper["position"] as? [String: Any],
                  let coin = p["coin"] as? String,
                  let size = decimal(p["szi"]), !size.isZero else { return nil }
            let lev = p["leverage"] as? [String: Any]
            return Position(
                coin: coin, size: size,
                entryPx: decimal(p["entryPx"]) ?? 0,
                positionValue: decimal(p["positionValue"]) ?? 0,
                unrealizedPnl: decimal(p["unrealizedPnl"]) ?? 0,
                liquidationPx: decimal(p["liquidationPx"]),
                leverage: (lev?["value"] as? NSNumber)?.intValue ?? 1,
                isCross: (lev?["type"] as? String) != "isolated")
        }
        return (summary, positions)
    }

    static func openOrders(_ any: Any?) -> [OpenOrder] {
        let list: [[String: Any]]
        if let array = any as? [[String: Any]] { list = array }
        else if let obj = any as? [String: Any], let orders = obj["orders"] as? [[String: Any]] { list = orders }
        else { return [] }
        return list.compactMap { o in
            guard let coin = o["coin"] as? String, let oid = int64(o["oid"]),
                  let px = decimal(o["limitPx"]), let sz = decimal(o["sz"]) else { return nil }
            return OpenOrder(coin: coin, isBuy: (o["side"] as? String) == "B", limitPx: px, size: sz, oid: oid)
        }
    }

    static func leverage(_ any: Any?) -> LeverageSetting? {
        guard let obj = any as? [String: Any], let lev = obj["leverage"] as? [String: Any],
              let value = (lev["value"] as? NSNumber)?.intValue else { return nil }
        return LeverageSetting(value: value, isCross: (lev["type"] as? String) != "isolated")
    }

    static func assetContext(_ any: Any?) -> AssetContext? {
        guard let c = any as? [String: Any], let mark = decimal(c["markPx"]) else { return nil }
        return AssetContext(markPx: mark, prevDayPx: decimal(c["prevDayPx"]), funding: decimal(c["funding"]),
                            openInterest: decimal(c["openInterest"]), dayNotionalVolume: decimal(c["dayNtlVlm"]))
    }

    /// candleSnapshot: [{t, o, h, l, c, ...}] with prices as strings, oldest first.
    static func candles(_ any: Any?) -> [Candle] {
        (any as? [[String: Any]] ?? []).compactMap { c in
            guard let t = int64(c["t"]), let o = decimal(c["o"]), let h = decimal(c["h"]),
                  let l = decimal(c["l"]), let close = decimal(c["c"]) else { return nil }
            return Candle(start: Date(timeIntervalSince1970: TimeInterval(t) / 1000), open: o, high: h, low: l, close: close)
        }
    }

    /// extraAgents: [{name, address, validUntil}].
    static func agentAddresses(_ any: Any?) -> [String] {
        (any as? [[String: Any]] ?? []).compactMap { ($0["address"] as? String)?.lowercased() }
    }
}
