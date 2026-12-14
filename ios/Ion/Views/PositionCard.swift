import SwiftUI

/// One open position: coin, side, PnL, the facts, its hidden stops, and Add hidden stop and Close.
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
            FactRow {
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
                        .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 44, radius: 12))
                        .accessibilityLabel("Add hidden stop to \(position.coin)")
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
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
            .disabled(shield.progress != nil)
            .accessibilityLabel("Close \(position.coin) and return the funds")
            .accessibilityIdentifier("closePrivate")
        } else {
            Button {
                let tappedAt = ContinuousClock.now
                Task { await model.close(position, tappedAt: tappedAt) }
            } label: {
                BusyLabel(text: "Close at market", busy: model.inFlight.contains(AppModel.closeKey(position.coin, .main)))
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
            .accessibilityLabel("Close \(position.coin) at market")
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
