import SwiftUI

/// One line under the receipt for the hidden stop sent with the last order.
struct StopNoteLine: View {
    let note: OrderTicket.StopNote

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch note {
            case .working(let text):
                ProgressView().controlSize(.mini).tint(Theme.secondary)
                Text(text).foregroundStyle(Theme.secondary)
            case .done(let text):
                Image(systemName: "lock.fill").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                Text(text)
            case .failed(let text):
                Image(systemName: "exclamationmark.circle").font(.system(size: 13, weight: .semibold)).accessibilityHidden(true)
                Text(text).foregroundStyle(Theme.error)
            }
        }
        .font(Typeface.sans(13, .medium))
        .foregroundStyle(Theme.text)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("stopNote")
    }
}
