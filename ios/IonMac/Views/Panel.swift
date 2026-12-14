import SwiftUI

/// The window's panels: one fill step up from the ground, separated by gaps, never by lines.
enum Panel {
    static let gap: CGFloat = 6
}

extension View {
    func panel() -> some View {
        background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}
