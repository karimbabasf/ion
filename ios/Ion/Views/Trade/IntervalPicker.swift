import SwiftUI

/// 1m to 1d, in a row under the price. Text chips; the chosen one sits one fill step up.
struct IntervalPicker: View {
    @Binding var selection: ChartInterval

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ChartInterval.allCases) { interval in
                let selected = interval == selection
                Button { selection = interval } label: {
                    Text(interval.rawValue)
                        .font(Typeface.mono(13, .medium))
                        .foregroundStyle(selected ? Theme.text : Theme.tertiary)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 28)
                        .background(selected ? Theme.raised : .clear, in: .rect(cornerRadius: 8, style: .continuous))
                        .frame(minWidth: Theme.control(44), minHeight: Theme.control(44))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(interval.spoken) candles")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("interval\(interval.rawValue)")
            }
            Spacer(minLength: 0)
        }
    }
}
