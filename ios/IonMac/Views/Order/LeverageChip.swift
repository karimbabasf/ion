import SwiftUI

/// The coin's leverage and margin mode; opens the shared leverage editor in a popover. A private
/// order trades from a fresh address, so the vault's setting does not apply to it.
struct LeverageChip: View {
    @Environment(AppModel.self) private var model
    @Environment(OrderTicket.self) private var ticket
    @Environment(WindowState.self) private var window

    var body: some View {
        Button { window.showLeverage = true } label: {
            HStack(spacing: 5) {
                if let lev = ticket.lev {
                    Text("\(lev.value)x").font(Typeface.mono(15, .medium))
                    Text(lev.isCross ? "Cross" : "Isolated").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.secondary)
                } else {
                    Text("Leverage").font(Typeface.sans(14, .medium))
                }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.tertiary)
            }
        }
        .buttonStyle(FillButtonStyle(fill: Theme.well, label: Theme.text, height: 52, radius: Theme.controlRadius))
        .frame(width: 112)
        .disabled(ticket.isPrivate || ticket.market == nil)
        .help("Leverage for \(model.selectedCoin) (⌘L)")
        .accessibilityLabel(ticket.lev.map { "Leverage \($0.value)x \($0.isCross ? "cross" : "isolated")" } ?? "Leverage")
        .accessibilityHint("Change leverage for \(model.selectedCoin)")
        .accessibilityIdentifier("leverageChip")
        .popover(isPresented: Bindable(window).showLeverage, arrowEdge: .leading) {
            if let market = ticket.market {
                LeverageEditor(market: market)
                    .frame(width: 340, height: 440)
                    .presentationBackground(Theme.ground)
            }
        }
    }
}
