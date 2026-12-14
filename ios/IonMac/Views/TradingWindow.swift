import SwiftUI

/// The desktop trading layout, the one traders know from Hyperliquid's web app: the market and its
/// vitals across the top, the chart in the middle, the order panel on the right, positions, orders
/// and hidden stops underneath, and the wallet in a column you can close.
struct TradingWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(OrderTicket.self) private var ticket
    @Environment(WindowState.self) private var window

    var body: some View {
        @Bindable var window = window
        VStack(spacing: 0) {
            TopBar()
            HStack(alignment: .top, spacing: Panel.gap) {
                VStack(spacing: Panel.gap) {
                    PriceChart(coin: model.selectedCoin, szDecimals: ticket.szDecimals, mid: ticket.mid,
                               lines: ticket.chartLines, height: nil)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .panel()
                    BottomPanel()
                        .frame(height: 272)
                }
                OrderPanel()
                    .frame(width: 304)
            }
            .padding([.horizontal, .bottom], Panel.gap)
        }
        .background(Theme.ground)
        .inspector(isPresented: $window.showWallet) {
            WalletPanel()
                .inspectorColumnWidth(min: 300, ideal: 340, max: 440)
        }
        .modifier(OrderTicketRules(ticket: ticket))
    }
}
