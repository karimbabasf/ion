import Foundation
import Observation

/// Candles for the chart: a candleSnapshot on open and on a timer, with the live mid folded into
/// the newest candle between loads. Read only; nothing here signs or sends.
@MainActor @Observable
final class CandleFeed {
    static let count = 72

    private(set) var candles: [Candle] = []
    private(set) var failed = false
    private var loaded: String?

    /// Runs until the task is cancelled (the view left, or the coin or timeframe changed).
    func run(coin: String, interval: ChartInterval) async {
        let key = "\(coin)/\(interval.rawValue)"
        if loaded != key {
            candles = []
            failed = false
            loaded = key
        }
        while !Task.isCancelled {
            let end = Date.now
            do {
                let list = try await HLHTTP.candles(coin: coin, interval: interval.rawValue,
                                                    from: end.addingTimeInterval(-interval.seconds * Double(Self.count)), to: end)
                guard !Task.isCancelled else { return }
                candles = Array(list.suffix(Self.count))
                failed = list.isEmpty
            } catch {
                guard !Task.isCancelled else { return }
                if candles.isEmpty { failed = true }
            }
            try? await Task.sleep(for: interval.refresh)
        }
    }

    /// The loaded candles with `mid` as the newest close, so the chart moves with the price.
    nonisolated static func live(_ candles: [Candle], mid: Decimal?, interval: ChartInterval, now: Date = .now) -> [Candle] {
        guard let mid, let last = candles.last else { return candles }
        var out = candles
        if now.timeIntervalSince(last.start) < interval.seconds {
            out[out.count - 1] = Candle(start: last.start, open: last.open, high: max(last.high, mid), low: min(last.low, mid), close: mid)
        } else {
            let steps = (now.timeIntervalSince(last.start) / interval.seconds).rounded(.down)
            out.append(Candle(start: last.start.addingTimeInterval(steps * interval.seconds),
                              open: last.close, high: max(last.close, mid), low: min(last.close, mid), close: mid))
            out.removeFirst()
        }
        return out
    }
}
