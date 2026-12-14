import SwiftUI

/// The menu bar: every action in the window has a command and a shortcut here. Nothing in the menu
/// sends an order; Long and Short are always a click on the button that names the side.
struct IonCommands: Commands {
    let window: WindowState
    let model: AppModel
    let ticket: OrderTicket
    let stops: StopsModel

    var body: some Commands {
        CommandMenu("Trade") {
            Button("Choose Market…") { window.showPicker = true }
                .keyboardShortcut("k")
                .disabled(model.phase != .ready)
            Button("Leverage…") { window.showLeverage = true }
                .keyboardShortcut("l")
                .disabled(model.phase != .ready || model.selectedMarket == nil || ticket.isPrivate)
            Button("Add Hidden Stop…") {
                window.panel = .positions
                window.addingStop = model.selectedCoin
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(model.phase != .ready || !stops.isAvailable || model.shownPosition(model.selectedCoin) == nil)
            Divider()
            Button("Leverage per Coin…") { window.walletSheet = .leverage }
                .disabled(model.phase != .ready)
        }
        CommandGroup(after: .sidebar) {
            Button(window.showWallet ? "Hide Wallet" : "Show Wallet") { window.showWallet.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.phase != .ready)
            Divider()
            ForEach(Array(WindowState.Panel.allCases.enumerated()), id: \.element) { index, panel in
                Button(panel.rawValue) { window.panel = panel }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                    .disabled(model.phase != .ready)
            }
        }
    }
}
