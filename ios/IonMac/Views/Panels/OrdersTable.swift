import SwiftUI

/// Resting limit orders with Cancel.
struct OrdersTable: View {
    @Environment(AppModel.self) private var model

    static let columns = [
        DenseColumn(title: "Coin", width: 90),
        DenseColumn(title: "Side", width: 90),
        DenseColumn(title: "Size", width: 80, alignment: .trailing),
        DenseColumn(title: "Price", width: 80, alignment: .trailing),
        DenseColumn(title: "Value", width: 80, alignment: .trailing),
        DenseColumn(title: "From mark", width: 80, alignment: .trailing),
        DenseColumn(title: "", width: 96, alignment: .trailing, fixed: true),
    ]

    var body: some View {
        let orders = model.shownOrders
        if orders.isEmpty {
            TableEmpty(title: "No open orders", detail: "A limit order that has not filled rests here until you cancel it.")
        } else {
            VStack(spacing: 0) {
                DenseHeader(columns: Self.columns)
                ScrollView {
                    VStack(spacing: 0) { ForEach(orders) { OrderTableRow(order: $0) } }
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

struct OrderTableRow: View {
    @Environment(AppModel.self) private var model
    let order: OpenOrder

    var body: some View {
        let c = OrdersTable.columns
        let sz = model.market(order.coin)?.szDecimals ?? 0
        let mid = model.mids[order.coin]
        DenseRow {
            Text(order.coin).font(Typeface.sans(15, .semibold)).foregroundStyle(Theme.text).cell(c[0])
            SideBadge(isLong: order.isBuy, title: order.isBuy ? "Buy" : "Sell", detail: "Limit").cell(c[1])
            mono(Fmt.size(order.size, szDecimals: sz)).cell(c[2])
            mono(Fmt.price(order.limitPx, szDecimals: sz)).cell(c[3])
            mono(Fmt.usd(order.size * order.limitPx)).cell(c[4])
            mono(mid.flatMap { $0 > 0 ? Fmt.percent((order.limitPx - $0) / $0) : nil } ?? Fmt.pending).cell(c[5])
            Button {
                Task { await model.cancel(order) }
            } label: {
                BusyLabel(text: "Cancel", busy: model.inFlight.contains("cancel:\(order.oid)"))
            }
            .buttonStyle(RowButtonStyle())
            .accessibilityLabel("Cancel \(order.coin) \(order.isBuy ? "buy" : "sell") limit")
            .cell(c[6])
        }
        .contextMenu {
            Button("Cancel Order") { Task { await model.cancel(order) } }
        }
    }

    private func mono(_ text: String) -> some View {
        Text(text).font(Typeface.mono(14)).foregroundStyle(Theme.secondary).lineLimit(1)
    }
}
