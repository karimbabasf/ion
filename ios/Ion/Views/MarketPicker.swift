import SwiftUI

struct MarketPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private static let pinned = ["BTC", "ETH", "SOL", "HYPE"]

    private var rows: [Market] {
        let all = model.markets
        let filtered = query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let pinned = Self.pinned.compactMap { name in filtered.first { $0.name == name } }
        let rest = filtered.filter { !Self.pinned.contains($0.name) }.sorted { $0.name < $1.name }
        return pinned + rest
    }

    var body: some View {
        NavigationStack {
            List(rows) { market in
                Button {
                    model.selectedCoin = market.name
                    Task { await model.refreshLeverage(coin: market.name) }
                    dismiss()
                } label: {
                    HStack {
                        Text(market.name).font(Typeface.sans(17, .medium)).foregroundStyle(Theme.text)
                        Text("\(market.maxLeverage)x").font(Typeface.mono(13)).foregroundStyle(Theme.tertiary)
                        Spacer()
                        Text(Fmt.price(model.mids[market.name], szDecimals: market.szDecimals))
                            .font(Typeface.mono(15))
                            .foregroundStyle(Theme.secondary)
                        if market.name == model.selectedCoin {
                            Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityAddTraits(market.name == model.selectedCoin ? .isSelected : [])
                .listRowBackground(Theme.surface)
                .listRowSeparator(.hidden)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search markets")
            .navigationTitle("Markets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }
}
