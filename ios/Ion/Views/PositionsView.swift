import SwiftUI

struct PositionsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        return HStack(alignment: .top) {
            stat("Equity", Fmt.usd(account?.accountValue), color: Theme.text)
            Spacer()
            stat("Unrealized PnL", pnl.map { Fmt.usd($0, signed: true) } ?? Fmt.usd(0),
                 color: pnl.map { Theme.direction($0 >= 0) } ?? Theme.text)
            Spacer()
            stat("Margin used", Fmt.usd(account?.marginUsed), color: Theme.text)
        }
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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: 20)
    }
}

struct PositionCard: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let position: Position
    var account: TradingAccount = .main
    @State private var addingStop = false
    @State private var returning = false

    private var isPrivate: Bool { account != .main }

    /// PnL on the margin the position holds (entry value over leverage), as exchanges show it.
    private var returnOnMargin: Decimal? {
        let margin = abs(position.size) * position.entryPx / Decimal(max(1, position.leverage))
        return margin > 0 ? position.unrealizedPnl / margin : nil
    }

    var body: some View {
        let szDecimals = model.market(position.coin)?.szDecimals ?? 0
        let hidden = stops.shownStops(for: account, coin: position.coin, mids: model.mids)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(position.coin).font(Typeface.sans(18, .semibold)).foregroundStyle(Theme.text)
                        SideBadge(isLong: position.isLong, detail: "\(position.leverage)x")
                        if isPrivate { PrivateTag() }
                    }
                    Text(position.isCross ? "Cross" : "Isolated").font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Fmt.usd(position.unrealizedPnl, signed: true))
                        .font(Typeface.mono(17, .medium))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                    if let returnOnMargin {
                        Text(Fmt.percent(returnOnMargin)).font(Typeface.mono(12, .medium))
                    }
                }
                .foregroundStyle(Theme.direction(position.unrealizedPnl >= 0))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Unrealized PnL")
                .accessibilityValue("\(Fmt.usd(position.unrealizedPnl, signed: true)), \(returnOnMargin.map { Fmt.percent($0) } ?? "")")
            }
            HStack(spacing: 0) {
                fact("Size", Fmt.size(abs(position.size), szDecimals: szDecimals))
                Spacer(minLength: 6)
                fact("Entry", Fmt.price(position.entryPx, szDecimals: szDecimals))
                Spacer(minLength: 6)
                fact("Mark", Fmt.price(model.mids[position.coin], szDecimals: szDecimals))
                Spacer(minLength: 6)
                fact("Liq. price", position.liquidationPx.map { Fmt.price($0, szDecimals: szDecimals) } ?? "None")
            }

            if !stops.isAvailable {
                Text(StopsModel.offMessage)
                    .font(Typeface.sans(13))
                    .foregroundStyle(Theme.tertiary)
                    .accessibilityIdentifier("stopsOff")
            } else if hidden.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "lock.open").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                    Text("No hidden stop").font(Typeface.sans(13, .medium))
                }
                .foregroundStyle(Theme.tertiary)
                .accessibilityElement(children: .combine)
            } else {
                HiddenStopList(list: hidden)
            }

            HStack(spacing: 8) {
                if stops.isAvailable {
                    Button { addingStop = true } label: { Text("Add hidden stop") }
                        .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 44, radius: Theme.controlRadius))
                        .accessibilityIdentifier("addStop")
                }
                closeButton
            }
            if let receipt = model.receipts.first(where: { $0.coin == position.coin && $0.kind == .close }),
               receipt.at.timeIntervalSinceNow > -10 {
                ReceiptRow(receipt: receipt)
            }
        }
        .padding(Theme.inset + 6)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
        .sheet(isPresented: $addingStop) { AddStopSheet(position: position, account: account) }
    }

    /// A vault position closes at market; a private one closes and sends its funds back to the
    /// private balance.
    @ViewBuilder
    private var closeButton: some View {
        if case .shielded(let address) = account {
            Button {
                returning = true
                Task { await shield.closePrivate(address); returning = false }
            } label: {
                BusyLabel(text: "Close and return", busy: returning)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: Theme.controlRadius))
            .disabled(shield.progress != nil)
            .accessibilityIdentifier("closePrivate")
        } else {
            Button {
                let tappedAt = ContinuousClock.now
                Task { await model.close(position, tappedAt: tappedAt) }
            } label: {
                BusyLabel(text: "Close at market", busy: model.inFlight.contains(AppModel.closeKey(position.coin, .main)))
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: Theme.controlRadius))
            .accessibilityIdentifier("close-\(position.coin)")
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(14, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct OrderRow: View {
    @Environment(AppModel.self) private var model
    let order: OpenOrder

    var body: some View {
        let szDecimals = model.market(order.coin)?.szDecimals ?? 0
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(order.coin).font(Typeface.sans(16, .semibold)).foregroundStyle(Theme.text)
                    SideBadge(isLong: order.isBuy, title: order.isBuy ? "Buy" : "Sell", detail: "Limit")
                }
                HStack(spacing: 14) {
                    labeled("Size", Fmt.size(order.size, szDecimals: szDecimals))
                    labeled("Price", Fmt.price(order.limitPx, szDecimals: szDecimals))
                }
            }
            Spacer()
            Button {
                Task { await model.cancel(order) }
            } label: {
                BusyLabel(text: "Cancel", busy: model.inFlight.contains("cancel:\(order.oid)"))
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
            .frame(width: 96)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    private func labeled(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(14)).foregroundStyle(Theme.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
