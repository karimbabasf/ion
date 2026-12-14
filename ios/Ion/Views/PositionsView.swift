import SwiftUI

struct PositionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Moves to another tab: the empty state's next step.
    var open: (MainTabs.Section) -> Void = { _ in }

    var body: some View {
        let positions = model.shownPositions
        let orders = model.shownOrders
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Positions")
                    .font(Typeface.sans(30, .semibold, relativeTo: .largeTitle))
                    .tracking(-0.5)
                    .foregroundStyle(Theme.text)
                    .padding(.top, 8)

                accountStrip(positions)

                if positions.isEmpty && privatePositions.isEmpty {
                    empty
                } else {
                    sectionHeader("Open", count: positions.count + privatePositions.count)
                    ForEach(positions) { PositionCard(position: $0) }
                    if !privatePositions.isEmpty {
                        ShieldStatusLine().padding(.horizontal, 4)
                        ForEach(privatePositions) { PrivatePositionCard(item: $0) }
                    }
                }

                if !orphanStops.isEmpty {
                    sectionHeader("Hidden stops without a position", count: orphanStops.count)
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(orphanStops) { HiddenStopRow(stop: $0, showsCoin: true) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .card()
                }

                if !orders.isEmpty {
                    sectionHeader("Open orders", count: orders.count)
                    ForEach(orders) { OrderRow(order: $0) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: positions)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: orders)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: shield.positions)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: stops.stops)
        }
        .background(Theme.ground)
    }

    /// A funding the pool refused ends as `.done` with nothing on its address.
    private var privatePositions: [PrivatePosition] { shield.positions.filter { $0.stage != .done } }

    /// Stops whose position is gone (a fired stop closed it, or it was closed by hand): still
    /// listed so they can be cleared.
    private var orphanStops: [HiddenStop] {
        stops.stops.filter { stop in
            if stop.account == TradingAccount.main.tag { return model.position(stop.coin) == nil }
            guard let item = privatePositions.first(where: { $0.id == stop.account }) else { return true }
            return item.coin != stop.coin
        }
    }

    private func accountStrip(_ positions: [Position]) -> some View {
        let account = model.shownAccount
        let pnl = positions.isEmpty ? nil : positions.reduce(Decimal(0)) { $0 + $1.unrealizedPnl }
        return FactRow {
            stat("Equity", Fmt.usd(account?.accountValue), color: Theme.text)
            Spacer()
            stat("Unrealized PnL", pnl.map { Fmt.usd($0, signed: true) } ?? Fmt.usd(0),
                 color: pnl.map { Theme.direction($0 >= 0) } ?? Theme.text)
            Spacer()
            stat("Margin used", Fmt.usd(account?.marginUsed), color: Theme.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func stat(_ label: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(16, .medium)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(Typeface.sans(15, .medium)).foregroundStyle(Theme.secondary)
            Text("\(count)").font(Typeface.mono(13, .medium)).foregroundStyle(Theme.tertiary)
        }
        .padding(.top, 8)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var empty: some View {
        let unfunded = (model.shownAccount?.accountValue ?? 0) == 0
        return VStack(alignment: .leading, spacing: 6) {
            Text(unfunded ? "Nothing to trade with yet" : "No open positions")
                .font(Typeface.sans(17, .medium))
                .foregroundStyle(Theme.text)
            Text(unfunded
                 ? "Send \(model.network.isMainnet ? "" : "testnet ")USDC to your vault address on the Wallet tab, then approve your trading key."
                 : "Fills show up here the moment they happen.")
                .font(Typeface.sans(15))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(unfunded ? "Open Wallet" : "Start a trade") { open(unfunded ? .wallet : .trade) }
                .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 48, radius: 12))
                .padding(.top, 8)
                .accessibilityIdentifier("emptyNextStep")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 20)
    }
}
