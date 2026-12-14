import SwiftUI

/// The hidden stop on the order ticket. Armed right after the fill: the phone encrypts it and an
/// attested enclave watches the price, so nobody sees it until it fires.
struct OrderStopRow: View {
    @Binding var isOn: Bool
    @Binding var priceText: String
    var focused: FocusState<Bool>.Binding
    /// The price the order fills near: the mid at market, the limit price on a limit.
    let reference: Decimal?
    /// Why it cannot be used here, or nil.
    let unavailable: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                        Text("Hidden stop").font(Typeface.sans(15, .medium))
                    }
                    .foregroundStyle(Theme.text)
                    Text(unavailable ?? "Nobody sees it until it fires, not even Hyperliquid.")
                        .font(Typeface.sans(12))
                        .foregroundStyle(Theme.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The Mac's switch hugs its label; full width puts it on the trailing edge, as on iOS.
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tint(Theme.accent)
            .disabled(unavailable != nil)
            .padding(.horizontal, 6)
            .accessibilityIdentifier("hiddenStopSwitch")

            if isOn {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        TextField("Stop price", text: $priceText)
                            .font(Typeface.mono(20, .medium, relativeTo: .title3))
                            .foregroundStyle(Theme.text)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                            .focused(focused)
                            .accessibilityLabel("Hidden stop price")
                            .accessibilityIdentifier("orderStopPrice")
                        if let distance {
                            Text(distance).font(Typeface.mono(13)).foregroundStyle(Theme.tertiary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: Theme.control(48))
                    .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                    Text("Below the price for a long, above it for a short.")
                        .font(Typeface.sans(12))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, 6)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var distance: String? {
        guard let price = AddStopSheet.parse(priceText), price > 0, let reference, reference > 0 else { return nil }
        let d = (price - reference) / reference
        let text = abs(d * 100).formatted(.number.precision(.fractionLength(2)).locale(Fmt.display))
        return "\(text)% \(d < 0 ? "below" : "above")"
    }
}
