import Observation

/// What the trading window shows: the market picker, the wallet column and the bottom panel's tab.
/// The menu bar's commands and the window share it.
@MainActor @Observable
final class WindowState {
    enum Panel: String, CaseIterable, Identifiable {
        case positions = "Positions", orders = "Open orders", stops = "Hidden stops"
        var id: Self { self }
    }

    var showPicker = false
    var panel: Panel = .positions
    /// The wallet column, open or closed across launches.
    var showWallet = IonStorage.current.string("mac.walletHidden") == nil {
        didSet { IonStorage.current.set(showWallet ? nil : "1", for: "mac.walletHidden") }
    }
}
