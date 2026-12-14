import SwiftUI

/// The venue's answer to the last order, cancel or close: what happened and how long it took.
struct ReceiptRow: View {
    @Environment(AppModel.self) private var model
    let receipt: OrderReceipt

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
                .font(Typeface.sans(14, .medium))
                .foregroundStyle(Theme.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text("\(receipt.latencyMs) ms")
                .font(Typeface.mono(14, .medium))
                .foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("receipt")
    }

    private var side: String { receipt.isBuy ? "Long" : "Short" }

    private var text: String {
        let what = receipt.kind == .close ? "Closed" : side
        switch receipt.outcome {
        case .success(.filled(let size, let px, _)): return "\(what) \(size) \(receipt.coin) at \(px)"
        case .success(.resting): return "\(side) \(receipt.coin) resting"
        case .success(.accepted): return "\(receipt.kind.rawValue) done"
        case .success(.rejected(let message)): return model.friendly(message)
        case .failure(let error): return error.message
        }
    }

    private var symbol: String {
        switch receipt.outcome {
        case .success(.filled), .success(.accepted): "checkmark"
        case .success(.resting): "clock"
        case .success(.rejected): "xmark"
        case .failure(let error): error.ambiguous ? "exclamationmark.triangle" : "xmark"
        }
    }

    private var color: Color {
        switch receipt.outcome {
        case .success(.filled), .success(.accepted), .success(.resting): Theme.text
        case .success(.rejected): Theme.error
        case .failure(let error): error.ambiguous ? Theme.warning : Theme.error
        }
    }
}
