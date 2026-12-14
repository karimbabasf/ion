import Observation

/// What the trading window shows: the market picker, the wallet column and the bottom panel's tab.
/// The menu bar's commands and the window share it.
@MainActor @Observable
final class WindowState {
    enum Panel: String, CaseIterable, Identifiable {
        case positions = "Positions", orders = "Open orders", stops = "Hidden stops"
        var id: Self { self }
    }

    enum WalletSheet: String, Identifiable {
        case leverage, backup
        var id: Self { self }
    }

    var showPicker = false
    var showLeverage = false
    var panel: Panel = .positions
    /// The coin of the position whose add-hidden-stop sheet is open.
    var addingStop: String?
    var walletSheet: WalletSheet?
    /// The wallet column, open or closed across launches.
    var showWallet = IonStorage.current.string("mac.walletHidden") == nil {
        didSet { IonStorage.current.set(showWallet ? nil : "1", for: "mac.walletHidden") }
    }
}
