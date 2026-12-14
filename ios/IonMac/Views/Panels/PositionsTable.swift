import SwiftUI

/// Every open position, the vault's and the private ones, one dense row each: size, value, entry,
/// mark, PnL with return on margin, liquidation, the hidden stop's state, and Add stop and Close.
struct PositionsTable: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield

    static let columns = [
        DenseColumn(title: "Coin", width: 150),
        DenseColumn(title: "Size", width: 70, alignment: .trailing),
        DenseColumn(title: "Value", width: 80, alignment: .trailing),
        DenseColumn(title: "Entry", width: 70, alignment: .trailing),
        DenseColumn(title: "Mark", width: 70, alignment: .trailing),
        DenseColumn(title: "PnL (ROE)", width: 120, alignment: .trailing),
        DenseColumn(title: "Liq. price", width: 70, alignment: .trailing),
        DenseColumn(title: "Hidden stop", width: 150),
        DenseColumn(title: "", width: 168, alignment: .trailing, fixed: true),
    ]

    private var privatePositions: [PrivatePosition] { shield.positions.filter { $0.stage != .done } }

    var body: some View {
        let positions = model.shownPositions
        if positions.isEmpty && privatePositions.isEmpty {
            let unfunded = (model.shownAccount?.accountValue ?? 0) == 0
            TableEmpty(title: unfunded ? "Nothing to trade with yet" : "No open positions",
                       detail: unfunded
                       ? "Send \(model.network.isMainnet ? "" : "testnet ")USDC to your deposit address in Wallet, then approve your trading key."
                       : "Fills show up here the moment they happen.")
        } else {
            VStack(spacing: 0) {
                DenseHeader(columns: Self.columns)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(positions) { PositionTableRow(position: $0, account: .main) }
                        ForEach(privatePositions) { item in
                            if item.stage == .open, let live = shield.live[item.id] {
                                PositionTableRow(position: live, account: .shielded(item.id))
                            } else {
                                PrivateStageRow(item: item)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

struct PositionTableRow: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    let position: Position
    let account: TradingAccount
    @Environment(WindowState.self) private var window
    @State private var addingStop = false
    @State private var returning = false

    private var c: [DenseColumn] { PositionsTable.columns }

    /// PnL on the margin the position holds (entry value over leverage), as exchanges show it.
    private var returnOnMargin: Decimal? {
        let margin = abs(position.size) * position.entryPx / Decimal(max(1, position.leverage))
        return margin > 0 ? position.unrealizedPnl / margin : nil
    }

    var body: some View {
        let sz = model.market(position.coin)?.szDecimals ?? 0
        let hidden = stops.shownStops(for: account, coin: position.coin, mids: model.mids)
        DenseRow {
            HStack(spacing: 6) {
                Text(position.coin).font(Typeface.sans(15, .semibold)).foregroundStyle(Theme.text)
                SideBadge(isLong: position.isLong, detail: "\(position.leverage)x")
                if account != .main { PrivateTag() }
            }
            .cell(c[0])
            mono(Fmt.size(abs(position.size), szDecimals: sz)).cell(c[1])
            mono(Fmt.usd(abs(position.positionValue))).cell(c[2])
            mono(Fmt.price(position.entryPx, szDecimals: sz)).cell(c[3])
            mono(Fmt.price(model.mids[position.coin], szDecimals: sz)).cell(c[4])
            Text("\(Fmt.usd(position.unrealizedPnl, signed: true)) \(returnOnMargin.map { Fmt.percent($0) } ?? "")")
                .font(Typeface.mono(14, .medium))
                .foregroundStyle(Theme.direction(position.unrealizedPnl >= 0))
                .lineLimit(1)
                .cell(c[5])
            mono(position.liquidationPx.map { Fmt.price($0, szDecimals: sz) } ?? "None").cell(c[6])
            stopCell(hidden).cell(c[7])
            HStack(spacing: 6) {
                if stops.isAvailable {
                    Button("Add stop") { addingStop = true }
                        .buttonStyle(RowButtonStyle(fill: Theme.accentFill, label: Theme.accent))
                        .accessibilityLabel("Add hidden stop to \(position.coin)")
                        .accessibilityIdentifier("addStop")
                }
                closeButton
            }
            .cell(c[8])
        }
        .contextMenu {
            if stops.isAvailable { Button("Add Hidden Stop…") { addingStop = true } }
            if case .shielded(let address) = account {
                Button("Close and Return Funds") { Task { await shield.closePrivate(address) } }
            } else {
                Button("Close at Market") {
                    let tappedAt = ContinuousClock.now
                    Task { await model.close(position, tappedAt: tappedAt) }
                }
            }
        }
        .sheet(isPresented: $addingStop) {
            AddStopSheet(position: position, account: account).frame(width: 460, height: 560)
        }
        // The menu's Add Hidden Stop opens the sheet for the vault position in the chart's coin.
        .onChange(of: window.addingStop, initial: true) { _, coin in
            guard coin == position.coin, account == .main else { return }
            addingStop = true
            window.addingStop = nil
        }
    }

    @ViewBuilder
    private func stopCell(_ hidden: [HiddenStop]) -> some View {
        if !stops.isAvailable {
            Text("Off on mainnet").font(Typeface.sans(14)).foregroundStyle(Theme.tertiary)
        } else if let stop = hidden.first {
            let sz = model.market(stop.coin)?.szDecimals ?? 0
            HStack(spacing: 6) {
                StopStateLabel(display: stops.display(stop))
                Text(Fmt.price(stop.trigger, szDecimals: sz)).font(Typeface.mono(14)).foregroundStyle(Theme.secondary)
                if hidden.count > 1 { Text("+\(hidden.count - 1)").font(Typeface.mono(13)).foregroundStyle(Theme.tertiary) }
            }
            .lineLimit(1)
        } else {
            HStack(spacing: 4) {
                Image(systemName: "lock.open").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
                Text("None").font(Typeface.sans(14))
            }
            .foregroundStyle(Theme.tertiary)
        }
    }

    @ViewBuilder
    private var closeButton: some View {
        if case .shielded(let address) = account {
            Button {
                returning = true
                Task { await shield.closePrivate(address); returning = false }
            } label: {
                BusyLabel(text: "Close and return", busy: returning)
            }
            .buttonStyle(RowButtonStyle())
            .disabled(shield.progress != nil)
            .accessibilityIdentifier("closePrivate")
        } else {
            Button {
                let tappedAt = ContinuousClock.now
                Task { await model.close(position, tappedAt: tappedAt) }
            } label: {
                BusyLabel(text: "Close", busy: model.inFlight.contains(AppModel.closeKey(position.coin, .main)))
            }
            .buttonStyle(RowButtonStyle())
            .help("Close \(position.coin) at market")
            .accessibilityLabel("Close \(position.coin) at market")
            .accessibilityIdentifier("close-\(position.coin)")
        }
    }

    private func mono(_ text: String) -> some View {
        Text(text).font(Typeface.mono(14)).foregroundStyle(Theme.secondary).lineLimit(1)
    }
}

/// A private position with no live Hyperliquid position yet (funding, waiting, returning) or one
/// left after its position closed: its stage in words and Return funds.
struct PrivateStageRow: View {
    @Environment(ShieldModel.self) private var shield
    let item: PrivatePosition
    @State private var returning = false

    private var stage: String {
        switch item.stage {
        case .funding: "Asking the pool for \(Fmt.usd(item.funding))"
        case .waitingForFunds: "Waiting for the pool's next batch"
        case .returning: "Returning funds to your private balance"
        case .open, .done: "No open position. Send the funds back to your private balance."
        }
    }

    var body: some View {
        let c = PositionsTable.columns
        DenseRow {
            HStack(spacing: 6) {
                Text(item.coin).font(Typeface.sans(15, .semibold)).foregroundStyle(Theme.text)
                SideBadge(isLong: item.isLong)
                PrivateTag()
            }
            .cell(c[0])
            Text(stage)
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("privateStage")
            if item.stage != .funding || shield.progress == nil {
                Button {
                    returning = true
                    Task { await shield.closePrivate(item.id); returning = false }
                } label: {
                    BusyLabel(text: "Return funds", busy: returning)
                }
                .buttonStyle(RowButtonStyle())
                .disabled(shield.progress != nil)
                .cell(c[8])
            }
        }
    }
}
