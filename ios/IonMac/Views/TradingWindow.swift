import SwiftUI

/// The desktop trading layout, the one traders know from Hyperliquid's web app: the market and its
/// vitals across the top, the chart in the middle, the order panel on the right, positions, orders
/// and hidden stops underneath, and the wallet in a column you can close.
struct TradingWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(OrderTicket.self) private var ticket
    @Environment(WindowState.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var window = window
        VStack(spacing: 0) {
            TopBar()
            VStack(spacing: Panel.gap) {
                HStack(alignment: .top, spacing: Panel.gap) {
                    PriceChart(coin: model.selectedCoin, szDecimals: ticket.szDecimals, mid: ticket.mid,
                               lines: ticket.chartLines, height: nil)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .panel()
                    OrderPanel()
                        .frame(width: 304)
                }
                // Full width under the chart and the ticket: the tables need the room.
                BottomPanel()
                    .frame(height: 252)
            }
            .padding([.horizontal, .bottom], Panel.gap)
        }
        // The top bar shares the title bar's strip with the window buttons.
        .ignoresSafeArea(.container, edges: .top)
        .background(Theme.ground)
        .overlay(alignment: .topLeading) {
            if window.showPicker {
                ZStack(alignment: .topLeading) {
                    // A click anywhere else closes it.
                    Color.black.opacity(0.001)
                        .onTapGesture { window.showPicker = false }
                        .accessibilityHidden(true)
                    MarketPickerPopover()
                        .padding(.leading, 64)
                        .padding(.top, 46)
                        .transition(.opacity.combined(with: .offset(y: -4)))
                }
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: window.showPicker)
        .inspector(isPresented: $window.showWallet) {
            WalletPanel()
                .inspectorColumnWidth(min: 300, ideal: 340, max: 440)
        }
        .modifier(OrderTicketRules(ticket: ticket))
        // Here, not in the wallet column: the menu opens these with the column closed too.
        .sheet(item: $window.walletSheet) { which in
            switch which {
            case .leverage:
                NavigationStack { LeverageView() }
                    .frame(width: 480, height: 580)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { window.walletSheet = nil } } }
            case .backup:
                NavigationStack { BackupView() }
                    .frame(width: 460, height: 520)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { window.walletSheet = nil } } }
            }
        }
    }
}
