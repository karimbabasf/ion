import SwiftUI

/// Shown until the vault approves this Mac's trading key: Hyperliquid rejects every order before.
struct ApprovalNotice: View {
    @Environment(AppModel.self) private var model
    @Environment(OrderTicket.self) private var ticket

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Trading key not approved").font(Typeface.sans(16, .medium)).foregroundStyle(Theme.text)
            Text(ticket.approveError ?? "Hyperliquid rejects orders until your vault approves it.")
                .font(Typeface.sans(14))
                .foregroundStyle(ticket.approveError == nil ? Theme.secondary : Theme.error)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("approveMessage")
            Button {
                Task { await ticket.approve() }
            } label: {
                BusyLabel(text: "Approve with \(ThisDevice.biometry)", busy: model.inFlight.contains("approve"), tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 48, radius: 16))
            .accessibilityIdentifier("approve")
        }
        .padding(10)
        .background(Theme.raised.opacity(0.5), in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
    }
}
