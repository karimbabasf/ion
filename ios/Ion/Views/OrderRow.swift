import SwiftUI

/// One resting limit order with its Cancel button.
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
            .frame(minWidth: 96).fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Cancel \(order.coin) \(order.isBuy ? "buy" : "sell") limit")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    private func labeled(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(14)).foregroundStyle(Theme.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
