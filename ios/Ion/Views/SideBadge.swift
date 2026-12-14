import SwiftUI

/// "Long 10x" or "Sell Limit": the side in its direction color on its direction fill. Words carry
/// the side too, so color is never the only signal.
struct SideBadge: View {
    let isLong: Bool
    var title: String?
    var detail: String?

    var body: some View {
        Text([title ?? (isLong ? "Long" : "Short"), detail].compactMap { $0 }.joined(separator: " "))
            .font(Typeface.sans(12, .semibold))
            .foregroundStyle(Theme.direction(isLong))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.directionFill(isLong), in: .rect(cornerRadius: 6, style: .continuous))
    }
}
