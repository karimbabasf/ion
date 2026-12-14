import SwiftUI

/// The venue's last answer (or why an order was refused before it left), the hidden stop's note,
/// and Long and Short. Pinned at the bottom of the order panel, so they never scroll away.
struct OrderActions: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(OrderTicket.self) private var ticket
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var focused: FocusState<Bool>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            receiptLine
            if let note = ticket.stopNote { StopNoteLine(note: note) }
            HStack(spacing: 8) {
                orderButton(isBuy: true)
                orderButton(isBuy: false)
            }
        }
        .padding(12)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: ticket.stopNote)
    }

    private var receiptLine: some View {
        ZStack {
            if let formError = ticket.formError {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
                    Text(formError).font(Typeface.sans(14, .medium)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.error)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("formError")
                .transition(.opacity)
            } else if ticket.isPrivate && (shield.progress != nil || shield.lastError != nil) {
                ShieldStatusLine()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("privateStatus")
                    .transition(.opacity)
            } else if let receipt = model.lastReceipt {
                ReceiptRow(receipt: receipt)
                    .id(receipt.id)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: model.lastReceipt?.id)
        .animation(.smooth(duration: 0.2), value: ticket.formError)
        .animation(.smooth(duration: 0.2), value: shield.progress)
    }

    private func orderButton(isBuy: Bool) -> some View {
        let kind = ticket.isPrivate ? "Private" : (ticket.isLimit ? "Limit" : "Market")
        return Button {
            // The clock starts here, at the committed click.
            let tappedAt = ContinuousClock.now
            focused.wrappedValue = false
            ticket.send(isBuy: isBuy, tappedAt: tappedAt)
        } label: {
            VStack(spacing: 1) {
                Text(isBuy ? "Long" : "Short").font(Typeface.sans(18, .semibold))
                Text(kind).font(Typeface.sans(13, .medium)).opacity(0.8)
            }
            .opacity(ticket.pendingSide == isBuy ? 0 : 1)
            .overlay { if ticket.pendingSide == isBuy { ProgressView().controlSize(.small).tint(Theme.direction(isBuy)) } }
        }
        .buttonStyle(FillButtonStyle(fill: Theme.directionFill(isBuy), label: Theme.direction(isBuy), height: 68, radius: 18))
        .disabled(ticket.isPrivate && shield.progress != nil)
        .help("\(isBuy ? "Long" : "Short") \(model.selectedCoin), \(kind.lowercased())\(ticket.stopOn ? ", with a hidden stop" : "")")
        .accessibilityLabel("\(isBuy ? "Long" : "Short"), \(kind.lowercased())\(ticket.stopOn ? ", with hidden stop" : "")")
        .accessibilityValue(ticket.pendingSide == isBuy ? "In progress" : "")
        .accessibilityIdentifier(isBuy ? "long" : "short")
    }
}
