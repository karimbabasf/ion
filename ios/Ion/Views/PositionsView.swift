import SwiftUI

struct PositionsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Positions")
                    .font(Typeface.sans(30, .semibold, relativeTo: .largeTitle))
                    .tracking(-0.5)
                    .foregroundStyle(Theme.text)
                    .padding(.top, 8)

                accountCard

                if model.positions.isEmpty {
                    empty
                } else {
                    ForEach(model.positions) { PositionCard(position: $0) }
                }

                if !model.openOrders.isEmpty {
                    Text("Open orders")
                        .font(Typeface.sans(15, .medium))
                        .foregroundStyle(Theme.secondary)
                        .padding(.top, 12)
                    ForEach(model.openOrders) { OrderRow(order: $0) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .animation(.smooth(duration: 0.3), value: model.positions)
            .animation(.smooth(duration: 0.3), value: model.openOrders)
        }
        .background(Theme.ground)
    }

    private var accountCard: some View {
        HStack(alignment: .top) {
            stat("Equity", Fmt.usd(model.account?.accountValue))
            Spacer()
            stat("Withdrawable", Fmt.usd(model.account?.withdrawable))
            Spacer()
            stat("Margin used", Fmt.usd(model.account?.marginUsed))
        }
        .card()
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(16, .medium)).foregroundStyle(Theme.text)
        }
        .accessibilityElement(children: .combine)
    }

    private var empty: some View {
        let unfunded = (model.account?.accountValue ?? 0) == 0
        return VStack(alignment: .leading, spacing: 6) {
            Text(unfunded ? "Nothing to trade with yet" : "No open positions")
                .font(Typeface.sans(17, .medium))
                .foregroundStyle(Theme.text)
            Text(unfunded
                 ? "Send testnet USDC to your vault address on the Wallet tab, then approve your trading key."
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let position: Position

    var body: some View {
        let market = model.market(position.coin)
        let szDecimals = market?.szDecimals ?? 0
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(position.coin).font(Typeface.sans(19, .semibold)).foregroundStyle(Theme.text)
                Text("\(position.isLong ? "Long" : "Short") \(position.leverage)x")
                    .font(Typeface.sans(14, .medium))
                    .foregroundStyle(Theme.direction(position.isLong))
                Spacer()
                Text(Fmt.usd(position.unrealizedPnl, signed: true))
                    .font(Typeface.mono(17, .medium))
                    .foregroundStyle(Theme.direction(position.unrealizedPnl >= 0))
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }
            HStack(spacing: 0) {
                fact("Size", Fmt.size(abs(position.size), szDecimals: szDecimals))
                Spacer(minLength: 6)
                fact("Entry", Fmt.price(position.entryPx, szDecimals: szDecimals))
                Spacer(minLength: 6)
                fact("Mark", Fmt.price(model.mids[position.coin], szDecimals: szDecimals))
                Spacer(minLength: 6)
                fact("Liq.", position.liquidationPx.map { Fmt.price($0, szDecimals: szDecimals) } ?? "None")
            }
            Button {
                let tappedAt = ContinuousClock.now
                Task { await model.close(position, tappedAt: tappedAt) }
            } label: {
                BusyLabel(text: "Close at market", busy: model.inFlight.contains(AppModel.closeKey(position.coin, .main)))
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: Theme.controlRadius))
            .accessibilityIdentifier("close-\(position.coin)")
            if let receipt = model.receipts.first(where: { $0.coin == position.coin && $0.kind == .close }),
               receipt.at.timeIntervalSinceNow > -10 {
                ReceiptRow(receipt: receipt)
            }
        }
        .padding(Theme.inset + 6)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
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
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(order.coin).font(Typeface.sans(16, .semibold)).foregroundStyle(Theme.text)
                    Text(order.isBuy ? "Buy" : "Sell").font(Typeface.sans(14, .medium)).foregroundStyle(Theme.direction(order.isBuy))
                }
                Text("\(Fmt.size(order.size, szDecimals: szDecimals)) at \(Fmt.price(order.limitPx, szDecimals: szDecimals))")
                    .font(Typeface.mono(14)).foregroundStyle(Theme.secondary)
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
}
