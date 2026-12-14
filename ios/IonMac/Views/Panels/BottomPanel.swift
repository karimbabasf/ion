import SwiftUI

/// Positions, open orders and hidden stops under the chart, one tab at a time (⌘1 to ⌘3), with the
/// account's equity, unrealized PnL and margin on the right of the tab strip.
struct BottomPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    @Environment(WindowState.self) private var window

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                ForEach(WindowState.Panel.allCases) { tab($0) }
                Spacer(minLength: 12)
                summary
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            switch window.panel {
            case .positions: PositionsTable()
            case .orders: OrdersTable()
            case .stops: StopsTable()
            }
        }
        .panel()
    }

    private func count(_ panel: WindowState.Panel) -> Int {
        switch panel {
        case .positions: model.shownPositions.count + shield.positions.filter { $0.stage != .done }.count
        case .orders: model.shownOrders.count
        case .stops: stops.shownAll(mids: model.mids).count
        }
    }

    private func tab(_ panel: WindowState.Panel) -> some View {
        let selected = window.panel == panel
        let n = count(panel)
        return Button { window.panel = panel } label: {
            HStack(spacing: 6) {
                Text(panel.rawValue).font(Typeface.sans(15, .medium))
                if n > 0 { Text("\(n)").font(Typeface.mono(13, .medium)).foregroundStyle(Theme.tertiary) }
            }
            .foregroundStyle(selected ? Theme.text : Theme.secondary)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(selected ? Theme.raised : .clear, in: .rect(cornerRadius: 8, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(panel.rawValue), \(n)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("tab-\(panel.id)")
    }

    private var summary: some View {
        let account = model.shownAccount
        let positions = model.shownPositions
        let pnl = positions.reduce(Decimal(0)) { $0 + $1.unrealizedPnl }
        return HStack(spacing: 18) {
            stat("Equity", Fmt.usd(account?.accountValue), Theme.text)
            stat("Unrealized PnL", Fmt.usd(pnl, signed: true), positions.isEmpty ? Theme.text : Theme.direction(pnl >= 0))
            stat("Margin used", Fmt.usd(account?.marginUsed), Theme.text)
        }
        .padding(.trailing, 4)
    }

    private func stat(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(14, .medium)).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }
}
