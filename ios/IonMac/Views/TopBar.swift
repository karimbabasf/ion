import SwiftUI

/// The market and what a trader checks before clicking: the pair picker, the price and its 24 hour
/// move, mark, volume, open interest and funding; the account and the wallet button on the right.
struct TopBar: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var coin: String { model.selectedCoin }
    private var market: Market? { model.selectedMarket }
    private var mid: Decimal? { model.mids[coin] }
    private var szDecimals: Int { market?.szDecimals ?? 0 }

    var body: some View {
        @Bindable var window = window
        let ctx = model.assetContext[coin]
        HStack(alignment: .center, spacing: 24) {
            Button { window.showPicker = true } label: {
                HStack(spacing: 8) {
                    Text("\(coin)-USD").font(Typeface.sans(21, .semibold))
                    if let market {
                        Text("\(market.maxLeverage)x").font(Typeface.mono(14, .medium)).foregroundStyle(Theme.tertiary)
                    }
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary)
                }
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(Theme.surface, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Choose a market (⌘K)")
            .accessibilityLabel("\(coin)-USD")
            .accessibilityHint("Change market")
            .accessibilityIdentifier("marketPicker")

            Text(Fmt.price(mid, szDecimals: szDecimals))
                .font(Typeface.mono(28, .medium))
                .tracking(-0.5)
                .foregroundStyle(Theme.text)
                .contentTransition(reduceMotion ? .identity : .numericText(value: mid?.double ?? 0))
                .animation(.snappy(duration: 0.25), value: mid)
                .frame(minWidth: 110, alignment: .leading)
                .accessibilityLabel("\(coin) price")
                .accessibilityValue(Fmt.price(mid, szDecimals: szDecimals))

            // Every vital when the window has room, the ones a trader checks first when it has less.
            ViewThatFits(in: .horizontal) {
                vitals(ctx, all: true)
                vitals(ctx, all: false)
                stat("24h change") { change }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            status
            Button { window.showWallet.toggle() } label: {
                Label("Wallet", systemImage: "sidebar.trailing")
                    .font(Typeface.sans(16, .medium))
                    .foregroundStyle(window.showWallet ? Theme.text : Theme.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(window.showWallet ? Theme.raised : Theme.surface, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(window.showWallet ? "Hide the wallet (⌥⌘I)" : "Show the wallet (⌥⌘I)")
            .accessibilityIdentifier("walletToggle")
        }
        // Clear of the window's close, minimize and zoom buttons.
        .padding(.leading, 84)
        .padding(.trailing, 12)
        .frame(height: 52)
    }

    private func vitals(_ ctx: AssetContext?, all: Bool) -> some View {
        HStack(spacing: 24) {
            stat("24h change") { change }
            stat("Mark") { value(ctx.map { Fmt.price($0.markPx, szDecimals: szDecimals) }) }
            if all {
                stat("24h volume") { value(ctx?.dayNotionalVolume.map { Fmt.compactUSD($0) }) }
                stat("Open interest") { value(ctx.flatMap { c in c.openInterest.map { Fmt.compactUSD($0 * c.markPx) } }) }
            }
            stat("Funding 1h") { value(ctx?.funding.map { Fmt.percent($0, fraction: 4) }) }
        }
    }

    @ViewBuilder
    private var change: some View {
        if let mid, let prev = model.prevDay[coin], prev > 0 {
            let change = (mid - prev) / prev
            Text("\(Fmt.usd(mid - prev, signed: true)) \(Fmt.percent(change))")
                .font(Typeface.mono(14, .medium))
                .foregroundStyle(Theme.direction(change >= 0))
                .lineLimit(1)
        } else {
            value(nil)
        }
    }

    /// Offline, and the network when it is the one with real money.
    @ViewBuilder
    private var status: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(model.network.isMainnet ? "Mainnet, real money" : "Testnet")
                .font(Typeface.sans(13, .medium))
                .foregroundStyle(model.network.isMainnet ? Theme.warning : Theme.tertiary)
                .accessibilityIdentifier("networkLabel")
            if !model.connected {
                Text("Offline").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.warning)
            }
        }
    }

    private func stat<V: View>(_ label: String, @ViewBuilder _ content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typeface.sans(13)).foregroundStyle(Theme.tertiary).lineLimit(1)
            content()
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private func value(_ text: String?, color: Color = Theme.secondary) -> some View {
        Text(text ?? Fmt.pending).font(Typeface.mono(14, .medium)).foregroundStyle(color).lineLimit(1)
    }
}
