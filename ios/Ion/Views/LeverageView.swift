import SwiftUI

/// Leverage is set per coin ahead of time, so a trade never waits on an extra round trip.
struct LeverageView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    private static let pinned = ["BTC", "ETH", "SOL", "HYPE"]

    private var rows: [Market] {
        let filtered = query.isEmpty ? model.markets : model.markets.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let pinned = Self.pinned.compactMap { name in filtered.first { $0.name == name } }
        return pinned + filtered.filter { !Self.pinned.contains($0.name) }.sorted { $0.name < $1.name }
    }

    var body: some View {
        List(rows) { market in
            NavigationLink { LeverageEditor(market: market) } label: {
                HStack {
                    Text(market.name).font(Typeface.sans(17, .medium)).foregroundStyle(Theme.text)
                    Spacer()
                    Text(model.leverage[market.name].map { "\($0.value)x \($0.isCross ? "cross" : "isolated")" } ?? "Default")
                        .font(Typeface.mono(14))
                        .foregroundStyle(Theme.secondary)
                }
                .frame(minHeight: 44)
            }
            .listRowBackground(Theme.surface)
            .listRowSeparator(.hidden)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .searchable(text: $query, prompt: "Search markets")
        .navigationTitle("Leverage")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task {
            // The pinned rows are the ones people change; the rest load when opened.
            for coin in Self.pinned where model.leverage[coin] == nil { await model.refreshLeverage(coin: coin) }
        }
    }
}

struct LeverageEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let market: Market
    @State private var value: Double = 10
    @State private var isCross = true
    @State private var saving = false
    @State private var error: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                editor
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Theme.ground)
        .navigationTitle("Leverage")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(market.name).font(Typeface.sans(15, .medium)).foregroundStyle(Theme.secondary)
                Text("\(Int(value))x")
                    .font(Typeface.mono(64, .medium, relativeTo: .largeTitle))
                    .tracking(-2)
                    .foregroundStyle(Theme.text)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: value))
                    .animation(.snappy(duration: 0.2), value: value)
            }
            .padding(.top, 12)

            VStack(alignment: .leading, spacing: 8) {
                Slider(value: $value, in: 1...Double(max(1, market.maxLeverage)), step: 1)
                    .tint(Theme.accent)
                    .accessibilityLabel("Leverage")
                    .accessibilityValue("\(Int(value)) times")
                HStack {
                    Text("1x"); Spacer(); Text("\(market.maxLeverage)x max")
                }
                .font(Typeface.mono(13))
                .foregroundStyle(Theme.tertiary)
            }
            .card()

            HStack(spacing: 4) {
                mode("Cross", selected: isCross) { isCross = true }
                mode("Isolated", selected: !isCross) { isCross = false }
            }
            .padding(4)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))

            Text(isCross
                 ? "Cross uses your whole balance as margin for this coin."
                 : "Isolated limits the margin at risk to what this position holds.")
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.secondary)

            Spacer()

            if let error {
                Text(error).font(Typeface.sans(14)).foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                Task {
                    saving = true
                    error = await model.setLeverage(coin: market.name, value: Int(value), isCross: isCross)
                    saving = false
                    if error == nil { dismiss() }
                }
            } label: {
                BusyLabel(text: "Save \(Int(value))x \(isCross ? "cross" : "isolated")", busy: saving, tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 56, radius: 18))
            .disabled(saving)
        }
    }

    private func load() async {
        if let current = model.leverage[market.name] {
            value = Double(current.value)
            isCross = current.isCross
        }
        await model.refreshLeverage(coin: market.name)
        if let current = model.leverage[market.name] {
            value = Double(min(current.value, market.maxLeverage))
            isCross = current.isCross
        }
    }

    private func mode(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Typeface.sans(15, .medium))
                .foregroundStyle(selected ? Theme.text : Theme.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Theme.raised : .clear, in: .rect(cornerRadius: 12, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
