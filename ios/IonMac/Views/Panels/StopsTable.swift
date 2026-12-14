import SwiftUI

/// Every hidden stop this Mac holds: where it sits, how far the mark is from it, and its state
/// (sealing, watched by the enclave, backstop only, fired). Live ones cancel; finished ones clear.
struct StopsTable: View {
    @Environment(AppModel.self) private var model
    @Environment(StopsModel.self) private var stops

    static let columns = [
        DenseColumn(title: "Coin", width: 90),
        DenseColumn(title: "Account", width: 80),
        DenseColumn(title: "Type", width: 90),
        DenseColumn(title: "Trigger", width: 80, alignment: .trailing),
        DenseColumn(title: "Size", width: 70, alignment: .trailing),
        DenseColumn(title: "Mark distance", width: 90, alignment: .trailing),
        DenseColumn(title: "State", width: 150),
        DenseColumn(title: "", width: 96, alignment: .trailing, fixed: true),
    ]

    var body: some View {
        let list = stops.shownAll(mids: model.mids)
        if !stops.isAvailable {
            TableEmpty(title: "Hidden stops are off", detail: StopsModel.offMessage)
        } else if list.isEmpty {
            TableEmpty(title: "No hidden stops",
                       detail: "Turn on Hidden stop in the order panel, or add one to an open position. Nobody sees it until it fires.")
        } else {
            VStack(spacing: 0) {
                DenseHeader(columns: Self.columns)
                ScrollView {
                    VStack(spacing: 0) { ForEach(list) { StopTableRow(stop: $0) } }
                }
            }
            .padding(.horizontal, 4)
        }
    }
}

struct StopTableRow: View {
    @Environment(AppModel.self) private var model
    @Environment(StopsModel.self) private var stops
    let stop: HiddenStop
    @State private var error: String?

    var body: some View {
        let c = StopsTable.columns
        let sz = model.market(stop.coin)?.szDecimals ?? 0
        let finished = stop.phase == .fired || stop.phase == .failed
        let mark = model.mids[stop.coin]
        DenseRow {
            Text(stop.coin).font(Typeface.sans(15, .semibold)).foregroundStyle(Theme.text).cell(c[0])
            Group {
                if stop.tradingAccount == .main {
                    Text("Vault").font(Typeface.sans(14)).foregroundStyle(Theme.secondary)
                } else {
                    PrivateTag()
                }
            }
            .cell(c[1])
            HStack(spacing: 4) {
                Image(systemName: "lock.fill").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
                Text(stop.kind == .stopLoss ? "Stop" : "Take-profit").font(Typeface.sans(14))
            }
            .foregroundStyle(Theme.text)
            .cell(c[2])
            mono(Fmt.price(stop.trigger, szDecimals: sz)).cell(c[3])
            mono(Fmt.size(stop.size, szDecimals: sz)).cell(c[4])
            mono(mark.flatMap { $0 > 0 ? Fmt.percent((stop.trigger - $0) / $0) : nil } ?? Fmt.pending).cell(c[5])
            VStack(alignment: .leading, spacing: 1) {
                StopStateLabel(display: stops.display(stop)).lineLimit(1)
                if let error { Text(error).font(Typeface.sans(13)).foregroundStyle(Theme.error).lineLimit(1) }
            }
            .cell(c[6])
            Button {
                Task { error = await stops.cancel(stop) }
            } label: {
                BusyLabel(text: finished ? "Clear" : "Cancel", busy: stops.inFlight.contains("cancel:\(stop.id)"))
            }
            .buttonStyle(RowButtonStyle())
            .accessibilityLabel("\(finished ? "Clear" : "Cancel") \(stop.coin) hidden \(stop.kind == .stopLoss ? "stop" : "take-profit")")
            .accessibilityIdentifier("cancelStop")
            .cell(c[7])
        }
        .help(stop.note ?? "")
        .contextMenu {
            Button(finished ? "Clear Stop" : "Cancel Stop") { Task { error = await stops.cancel(stop) } }
        }
    }

    private func mono(_ text: String) -> some View {
        Text(text).font(Typeface.mono(14)).foregroundStyle(Theme.secondary).lineLimit(1)
    }
}
