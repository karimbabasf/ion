import Charts
import SwiftUI

/// Candles from Hyperliquid's candleSnapshot, the live mid folded into the newest one, and your
/// own levels drawn across: entry, hidden stops, and the stop on the order you are about to send.
struct PriceChart: View {
    let coin: String
    let szDecimals: Int
    let mid: Decimal?
    let lines: [ChartLine]
    /// Nil fills the space it is given (the Mac's chart panel); the phone gives it a fixed height.
    var height: CGFloat? = 196

    @AppStorage("chartInterval") private var interval: ChartInterval = .m15
    @State private var feed = CandleFeed()
    @State private var plotWidth: CGFloat = 360

    /// Empty slots right of the newest candle, where the last price tag sits.
    private static let rightPad = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            IntervalPicker(selection: $interval)
            ZStack {
                let candles = CandleFeed.live(feed.candles, mid: mid, interval: interval)
                if candles.isEmpty {
                    if feed.failed {
                        Text("Chart did not load. Retrying.")
                            .font(Typeface.sans(13))
                            .foregroundStyle(Theme.tertiary)
                    } else {
                        ProgressView().tint(Theme.secondary)
                    }
                } else {
                    chart(candles)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: height ?? 160, maxHeight: height ?? .infinity)
        }
        .task(id: "\(coin)/\(interval.rawValue)") { await feed.run(coin: coin, interval: interval) }
    }

    private func chart(_ candles: [Candle]) -> some View {
        let (low, high) = Self.domain(candles, lines)
        let shown = lines.filter { $0.price >= low && $0.price <= high }
        let span = high - low
        let bodyWidth = max(1, min(7, plotWidth / CGFloat(candles.count + Self.rightPad) * 0.62))
        let ticks = Self.timeTicks(candles.count)
        return Chart {
            ForEach(candles.indices, id: \.self) { i in
                let c = candles[i]
                let up = c.close >= c.open
                // A flat candle still shows a sliver of body.
                let minBody = span * Decimal(string: "0.004")!
                let bodyLow = min(c.open, c.close), bodyHigh = max(max(c.open, c.close), bodyLow + minBody)
                RuleMark(x: .value("Time", i), yStart: .value("Low", c.low.double), yEnd: .value("High", c.high.double))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .foregroundStyle(Theme.direction(up))
                RectangleMark(x: .value("Time", i), yStart: .value("Open", bodyLow.double), yEnd: .value("Close", bodyHigh.double),
                              width: .fixed(bodyWidth))
                    .foregroundStyle(Theme.direction(up))
            }
            ForEach(shown) { line in
                RuleMark(y: .value("Level", line.price.double))
                    .lineStyle(Self.stroke(line.kind))
                    .foregroundStyle(Self.color(line.kind))
                    .annotation(position: .top, alignment: .leading, spacing: 2) {
                        levelLabel(line)
                    }
            }
            if let last = candles.last {
                RuleMark(y: .value("Last", last.close.double))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    .foregroundStyle(Theme.tertiary)
                    .annotation(position: .overlay, alignment: .trailing) {
                        Text(Fmt.price(last.close, szDecimals: szDecimals))
                            .font(Typeface.mono(11, .medium))
                            .foregroundStyle(Theme.ground)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(Theme.direction(last.close >= last.open), in: .rect(cornerRadius: 4, style: .continuous))
                    }
            }
        }
        .chartXScale(domain: -1...(candles.count + Self.rightPad))
        .chartYScale(domain: low.double...high.double)
        .chartXAxis {
            AxisMarks(values: ticks) { value in
                AxisValueLabel {
                    if let i = value.as(Int.self), candles.indices.contains(i) {
                        Text(timeLabel(candles[i].start))
                            .font(Typeface.mono(11))
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(Theme.surface)
                AxisValueLabel {
                    if let y = value.as(Double.self) {
                        Text(Fmt.price(Decimal(y), szDecimals: szDecimals))
                            .font(Typeface.mono(11))
                            .foregroundStyle(Theme.tertiary)
                    }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { plotWidth = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(coin) \(interval.spoken) chart")
        .accessibilityValue(summary(candles))
        .accessibilityIdentifier("priceChart")
    }

    private func levelLabel(_ line: ChartLine) -> some View {
        HStack(spacing: 3) {
            if line.kind != .entry {
                Image(systemName: "lock.fill").font(.system(size: 8, weight: .semibold)).accessibilityHidden(true)
            }
            Text("\(line.label) \(Fmt.price(line.price, szDecimals: szDecimals))")
                .font(Typeface.mono(11, .medium))
        }
        .foregroundStyle(Self.color(line.kind))
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(Theme.ground.opacity(0.85), in: .rect(cornerRadius: 4, style: .continuous))
    }

    private func timeLabel(_ date: Date) -> String {
        interval == .d1 ? date.formatted(.dateTime.month(.abbreviated).day())
                        : date.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated)).minute())
    }

    private func summary(_ candles: [Candle]) -> String {
        guard let last = candles.last, let high = candles.map(\.high).max(), let low = candles.map(\.low).min() else { return "" }
        let levels = lines.map { ", \($0.label) \(Fmt.price($0.price, szDecimals: szDecimals))" }.joined()
        return "Last \(Fmt.price(last.close, szDecimals: szDecimals)), high \(Fmt.price(high, szDecimals: szDecimals)), low \(Fmt.price(low, szDecimals: szDecimals))\(levels)"
    }

    /// The candles' range, stretched to take in a level that sits near it, plus a margin. A level
    /// far outside would flatten the candles, so it is left off.
    private static func domain(_ candles: [Candle], _ lines: [ChartLine]) -> (Decimal, Decimal) {
        var low = candles.map(\.low).min() ?? 0
        var high = candles.map(\.high).max() ?? 0
        let range = max(high - low, high * Decimal(string: "0.001")!)
        for line in lines where line.price >= low - range && line.price <= high + range {
            low = min(low, line.price)
            high = max(high, line.price)
        }
        let pad = max(high - low, range) * Decimal(string: "0.08")!
        return (low - pad, high + pad)
    }

    private static func timeTicks(_ count: Int) -> [Int] {
        guard count > 6 else { return [] }
        return [count / 6, count / 2, count * 5 / 6]
    }

    private static func stroke(_ kind: ChartLine.Kind) -> StrokeStyle {
        switch kind {
        case .entry: StrokeStyle(lineWidth: 1)
        case .hiddenStop: StrokeStyle(lineWidth: 1, dash: [5, 3])
        case .pendingStop: StrokeStyle(lineWidth: 1, dash: [2, 2])
        }
    }

    private static func color(_ kind: ChartLine.Kind) -> Color {
        switch kind {
        case .entry: Theme.secondary
        case .hiddenStop, .pendingStop: Theme.text
        }
    }
}

extension Decimal {
    /// For drawing only; wire values stay Decimal.
    var double: Double { NSDecimalNumber(decimal: self).doubleValue }
}
