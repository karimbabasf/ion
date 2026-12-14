import SwiftUI

/// The pair and its price, the way every perps app opens: pair picker top left, the price under
/// it with the 24h change, and the market's vitals to the right.
struct MarketBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    let pick: () -> Void

    private var coin: String { model.selectedCoin }
    private var market: Market? { model.selectedMarket }
    private var mid: Decimal? { model.mids[coin] }
    private var szDecimals: Int { market?.szDecimals ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Button(action: pick) {
                    HStack(spacing: 6) {
                        Text("\(coin)-USD").font(Typeface.sans(20, .semibold, relativeTo: .title3))
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.secondary)
                    }
                    .foregroundStyle(Theme.text)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .accessibilityLabel("\(coin)-USD")
                .accessibilityHint("Change market")
                .accessibilityIdentifier("marketPicker")
                if let market {
                    Text("Perp \(market.maxLeverage)x")
                        .font(Typeface.sans(13, .medium))
                        .foregroundStyle(Theme.tertiary)
                }
                Spacer(minLength: 8)
                if !model.connected {
                    Text("Offline").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.warning)
                }
            }

            // Side by side; stacked at accessibility sizes. No Spacer in the stacked form: in the
            // pinned header it would grow to fill the screen.
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    priceBlock
                    vitals
                }
            } else {
                HStack(alignment: .top, spacing: 12) {
                    priceBlock
                    Spacer(minLength: 0)
                    vitals
                }
            }
        }
    }

    private var priceBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Fmt.price(mid, szDecimals: szDecimals))
                .font(Typeface.mono(30, .medium, relativeTo: .largeTitle))
                .tracking(-1)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .contentTransition(reduceMotion ? .identity : .numericText(value: mid?.double ?? 0))
                .animation(.snappy(duration: 0.25), value: mid)
                .accessibilityLabel("\(coin) price")
                .accessibilityValue(Fmt.price(mid, szDecimals: szDecimals))
                .accessibilityIdentifier("price")
            change
        }
        .layoutPriority(1)
    }

    @ViewBuilder
    private var change: some View {
        if let mid, let prev = model.prevDay[coin], prev > 0 {
            let change = (mid - prev) / prev
            HStack(spacing: 6) {
                Text(Fmt.percent(change))
                    .font(Typeface.mono(14, .medium))
                    .foregroundStyle(Theme.direction(change >= 0))
                Text("24h").font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            }
            .accessibilityElement(children: .combine)
        } else {
            Text(Fmt.pending).font(Typeface.mono(14)).foregroundStyle(Theme.tertiary)
        }
    }

    /// Mark, funding, open interest and volume: what a trader checks before tapping.
    private var vitals: some View {
        let ctx = model.assetContext[coin]
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                stat("Mark", ctx.map { Fmt.price($0.markPx, szDecimals: szDecimals) } ?? Fmt.pending)
                stat("Funding 1h", ctx?.funding.map { Fmt.percent($0, fraction: 4) } ?? Fmt.pending)
            }
            GridRow {
                stat("Open interest", ctx.flatMap { c in c.openInterest.map { Fmt.compactUSD($0 * c.markPx) } } ?? Fmt.pending)
                stat("24h volume", ctx?.dayNotionalVolume.map { Fmt.compactUSD($0) } ?? Fmt.pending)
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(Typeface.sans(11)).foregroundStyle(Theme.tertiary).lineLimit(1)
            Text(value).font(Typeface.mono(12, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}
