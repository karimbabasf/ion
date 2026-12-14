import SwiftUI

/// Every perp, searchable: type to filter, arrows to move, Return to pick, Esc or a click outside to
/// close. It drops down from the pair button inside the window, as on Hyperliquid's web app.
struct MarketPickerPopover: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var window
    @State private var query = ""
    @State private var highlighted: String?
    @FocusState private var searching: Bool

    private var rows: [Market] { model.markets.pickerRows(matching: query) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.tertiary)
                TextField("Search markets", text: $query)
                    .textFieldStyle(.plain)
                    .font(Typeface.sans(16))
                    .foregroundStyle(Theme.text)
                    .focused($searching)
                    .onSubmit { pick(highlighted ?? rows.first?.name) }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .accessibilityIdentifier("marketSearch")
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))

            HStack {
                Text("Market").frame(maxWidth: .infinity, alignment: .leading)
                Text("Price").frame(width: 96, alignment: .trailing)
                Text("24h").frame(width: 72, alignment: .trailing)
            }
            .font(Typeface.sans(13))
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { market in
                            row(market).id(market.name)
                        }
                    }
                }
                .onChange(of: highlighted) { _, name in
                    if let name { proxy.scrollTo(name, anchor: .center) }
                }
                .onAppear { if let name = highlighted { proxy.scrollTo(name, anchor: .center) } }
            }
            if rows.isEmpty {
                Text(model.markets.isEmpty ? "Markets are loading." : "No market matches \u{201C}\(query)\u{201D}.")
                    .font(Typeface.sans(15))
                    .foregroundStyle(Theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.bottom, 12)
            }
        }
        .padding(10)
        .frame(width: 400, height: 480)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
        // A neutral depth shadow lifts it off the chart; no outline.
        .shadow(color: .black.opacity(0.45), radius: 28, y: 14)
        .onExitCommand { window.showPicker = false }
        .onAppear {
            highlighted = model.selectedCoin
            searching = true
        }
        .onChange(of: query) { highlighted = rows.first?.name }
    }

    private func row(_ market: Market) -> some View {
        let mid = model.mids[market.name]
        let selected = market.name == highlighted
        return Button { pick(market.name) } label: {
            HStack {
                HStack(spacing: 6) {
                    Text(market.name).font(Typeface.sans(16, .medium)).foregroundStyle(Theme.text)
                    Text("\(market.maxLeverage)x").font(Typeface.mono(13)).foregroundStyle(Theme.tertiary)
                    if market.name == model.selectedCoin {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent)
                            .accessibilityLabel("Current market")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(Fmt.price(mid, szDecimals: market.szDecimals))
                    .font(Typeface.mono(14))
                    .foregroundStyle(Theme.secondary)
                    .frame(width: 96, alignment: .trailing)
                changeText(market.name, mid: mid).frame(width: 72, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(selected ? Theme.raised : .clear, in: .rect(cornerRadius: 8, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { if $0 { highlighted = market.name } }
        .accessibilityAddTraits(market.name == model.selectedCoin ? .isSelected : [])
    }

    @ViewBuilder
    private func changeText(_ coin: String, mid: Decimal?) -> some View {
        if let mid, let prev = model.prevDay[coin], prev > 0 {
            let change = (mid - prev) / prev
            Text(Fmt.percent(change)).font(Typeface.mono(14)).foregroundStyle(Theme.direction(change >= 0))
        } else {
            Text(Fmt.pending).font(Typeface.mono(14)).foregroundStyle(Theme.tertiary)
        }
    }

    private func move(_ step: Int) {
        let names = rows.map(\.name)
        guard !names.isEmpty else { return }
        let current = highlighted.flatMap { names.firstIndex(of: $0) } ?? -1
        highlighted = names[max(0, min(names.count - 1, current + step))]
    }

    private func pick(_ name: String?) {
        guard let name else { return }
        model.selectedCoin = name
        Task { await model.refreshLeverage(coin: name) }
        window.showPicker = false
    }
}
