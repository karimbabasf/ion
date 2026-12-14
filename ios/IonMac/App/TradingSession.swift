import AppKit
import SwiftUI

/// The phone relocks trading after five minutes in the background. The Mac's background is Ion
/// not being the active app, or the screen being locked: the same AppModel calls, the same timeout.
struct TradingSession: ViewModifier {
    let model: AppModel
    @State private var away = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in leave() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in back() }
            .onReceive(DistributedNotificationCenter.default().publisher(for: Self.screenLocked)) { _ in leave() }
            .onReceive(DistributedNotificationCenter.default().publisher(for: Self.screenUnlocked)) { _ in
                if NSApp.isActive { back() }
            }
    }

    private static let screenLocked = Notification.Name("com.apple.screenIsLocked")
    private static let screenUnlocked = Notification.Name("com.apple.screenIsUnlocked")

    /// Only the first of resign and lock starts the clock.
    private func leave() {
        guard !away else { return }
        away = true
        model.sceneBackground()
    }

    private func back() {
        away = false
        model.sceneActive()
    }
}
