import SwiftUI

/// The hidden stops on one account and coin, each with its state in words and a cancel.
struct HiddenStopList: View {
    let list: [HiddenStop]

    var body: some View {
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Hidden stops").font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
                ForEach(list) { HiddenStopRow(stop: $0) }
            }
            .padding(.top, 2)
        }
    }
}

struct HiddenStopRow: View {
    @Environment(AppModel.self) private var model
    @Environment(StopsModel.self) private var stops
    let stop: HiddenStop
    var showsCoin = false
    @State private var error: String?

    var body: some View {
        let display = stops.display(stop)
        let szDecimals = model.market(stop.coin)?.szDecimals ?? 0
        let finished = stop.phase == .fired || stop.phase == .failed
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(showsCoin ? stop.coin + " " : "")\(stop.kind == .stopLoss ? "Stop" : "Take-profit") at \(Fmt.price(stop.trigger, szDecimals: szDecimals))")
                        .font(Typeface.sans(15, .medium))
                        .foregroundStyle(Theme.text)
                    Text("\(Fmt.size(stop.size, szDecimals: szDecimals)) \(stop.coin)")
                        .font(Typeface.mono(13))
                        .foregroundStyle(Theme.tertiary)
                    StopStateLabel(display: display)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("stopRow")
                Spacer(minLength: 8)
                Button {
                    Task { error = await stops.cancel(stop) }
                } label: {
                    BusyLabel(text: finished ? "Clear" : "Cancel", busy: stops.inFlight.contains("cancel:\(stop.id)"))
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
                .frame(minWidth: 92)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("\(finished ? "Clear" : "Cancel") \(stop.kind == .stopLoss ? "stop" : "take-profit") at \(Fmt.price(stop.trigger, szDecimals: szDecimals))")
                .accessibilityIdentifier("cancelStop")
            }
            if let error {
                Text(error)
                    .font(Typeface.sans(13))
                    .foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // The seal lands, or fails, long after the sheet closed: say so to VoiceOver.
        .onChange(of: display) { _, now in
            AccessibilityNotification.Announcement("\(stop.coin) \(stop.kind == .stopLoss ? "stop" : "take-profit"): \(StopStateLabel(display: now).text)").post()
        }
    }
}

/// A stop's state as words and one symbol. No pills: color follows meaning, and green and red
/// stay reserved for long and short.
struct StopStateLabel: View {
    let display: StopsModel.Display

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if display == .sealing {
                ProgressView().controlSize(.mini).tint(Theme.secondary)
            } else {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
            }
            Text(text)
                .font(Typeface.sans(13, .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(color)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    var text: String {
        switch display {
        case .sealing: "Sealing"
        case .watched: "Watched by enclave"
        case .backstopOnly: "Backstop only"
        case .fired: "Fired"
        case .failed(let note): note
        }
    }

    private var symbol: String {
        switch display {
        case .sealing, .watched: "eye"
        case .backstopOnly: "exclamationmark.triangle"
        case .fired: "checkmark"
        case .failed: "xmark"
        }
    }

    private var color: Color {
        switch display {
        case .sealing: Theme.secondary
        case .watched: Theme.text
        case .backstopOnly: Theme.warning
        case .fired: Theme.text
        case .failed: Theme.error
        }
    }
}

/// Stop or take-profit, price and size, then Seal. Closes once the stop is in the list; the row
/// carries it from Sealing to Watched.
struct AddStopSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(StopsModel.self) private var stops
    @Environment(\.dismiss) private var dismiss
    let position: Position
    let account: TradingAccount

    @State private var kind: HiddenStop.Kind = .stopLoss
    @State private var priceText = ""
    @State private var sizeText = ""
    @State private var error: String?
    @State private var baseline: Int?
    @State private var closed = false
    @FocusState private var focused: Bool

    private var szDecimals: Int { model.market(position.coin)?.szDecimals ?? 0 }
    /// Fresh marks only: a frozen one would prefill a trigger on the wrong side (security review I6).
    private var mark: Decimal? { model.freshMark(position.coin) }
    private var busy: Bool { stops.inFlight.contains("add:\(account.tag):\(position.coin)") }
    private var count: Int { stops.stops(for: account, coin: position.coin).count }
    private var price: Decimal? { Self.parse(priceText) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Hyperliquid sees nothing until it fires. Your \(ThisDevice.name) encrypts it; an attested enclave watches the price.")
                        .font(Typeface.sans(14))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 4) {
                        SegmentButton(title: "Stop", selected: kind == .stopLoss) { kind = .stopLoss }
                            .accessibilityIdentifier("kindStop")
                        SegmentButton(title: "Take-profit", selected: kind == .takeProfit) { kind = .takeProfit }
                            .accessibilityIdentifier("kindTakeProfit")
                    }
                    .padding(4)
                    .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))

                    field("Trigger price", text: $priceText, id: "stopPrice") {
                        HStack {
                            Text("Mark \(Fmt.price(mark, szDecimals: szDecimals))")
                                .accessibilityIdentifier("stopMark")
                            Spacer()
                            if let distance { Text(distance) }
                        }
                    }
                    field("Size in \(position.coin)", text: $sizeText, id: "stopSize") {
                        Text("Position \(Fmt.size(abs(position.size), szDecimals: szDecimals)) \(position.coin)")
                    }

                    if kind == .stopLoss {
                        Text("Until the seal confirms, a public safety stop sits \(percent(stops.disasterDistance)) beyond your stop. It is removed once the enclave holds your stop.")
                            .font(Typeface.sans(13))
                            .foregroundStyle(Theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("safetyLine")
                    }

                    if let error {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "exclamationmark.circle").font(.system(size: 13, weight: .semibold)).accessibilityHidden(true)
                            Text(error).font(Typeface.sans(14, .medium)).fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(Theme.error)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("stopError")
                    }

                    Button(action: seal) {
                        BusyLabel(text: kind == .stopLoss ? "Seal stop" : "Seal take-profit", busy: busy, tint: Theme.accent)
                    }
                    .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 52, radius: Theme.controlRadius))
                    .disabled(busy)
                    .accessibilityIdentifier("sealStop")
                }
                .padding(Theme.space(20))
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .background(Theme.ground)
            .navigationTitle("Hidden stop on \(position.coin)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { close() }.font(Typeface.sans(16))
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = false }.font(Typeface.sans(16, .semibold))
                }
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Theme.ground)
        .onAppear {
            sizeText = HLWire.string(abs(position.size))
            prefill()
        }
        .onChange(of: kind) { prefill(); error = nil }
        .onChange(of: mark == nil) { if priceText.isEmpty { prefill() } }
        .onChange(of: count) { _, new in
            if let baseline, new > baseline { close() }
        }
    }

    /// The trigger's distance from the mark, in words.
    private var distance: String? {
        guard let price, let mark, mark > 0 else { return nil }
        let d = (price - mark) / mark
        let text = abs(d * 100).formatted(.number.precision(.fractionLength(2)).locale(Fmt.display))
        return "\(text)% \(d < 0 ? "below" : "above")"
    }

    private func field<Footer: View>(_ label: String, text: Binding<String>, id: String, @ViewBuilder footer: () -> Footer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
            TextField("0", text: text)
                .font(Typeface.mono(22, .medium, relativeTo: .title2))
                .foregroundStyle(Theme.text)
                #if os(iOS)
                .keyboardType(.decimalPad)
                #endif
                .focused($focused)
                .padding(.horizontal, 14)
                .frame(minHeight: Theme.control(52))
                .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
            footer()
                .font(Typeface.mono(13))
                .foregroundStyle(Theme.tertiary)
                .padding(.horizontal, 4)
        }
    }

    /// 2% from the mark, on the side the stop guards, rounded away from the mark.
    private func prefill() {
        guard let mark else { return }
        let below = position.isLong == (kind == .stopLoss)
        let raw = mark * (below ? Decimal(string: "0.98")! : Decimal(string: "1.02")!)
        priceText = HLWire.string(HLWire.validPrice(raw, szDecimals: szDecimals, isBuy: below))
    }

    private func seal() {
        focused = false
        guard let price, price > 0 else { error = "Enter a trigger price."; return }
        guard let size = Self.parse(sizeText), size > 0 else { error = "Enter a size."; return }
        error = nil
        baseline = count
        let (position, account, kind) = (position, account, kind)
        Task {
            let result = await stops.add(position: position, account: account, kind: kind, trigger: price, size: size)
            baseline = nil
            if let result { error = result } else { close() }
        }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        dismiss()
    }

    private func percent(_ d: Decimal) -> String {
        (d * 100).formatted(.number.precision(.fractionLength(0...1)).locale(Fmt.display)) + "%"
    }

    static func parse(_ text: String) -> Decimal? {
        Decimal(string: text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces), locale: HLWire.posix)
    }
}

/// One segment of a two-way choice, drawn like the Market and Limit control on Trade.
struct SegmentButton: View {
    let title: String
    let selected: Bool
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Typeface.sans(15, .medium))
                .foregroundStyle(selected ? Theme.text : (enabled ? Theme.secondary : Theme.tertiary))
                .frame(maxWidth: .infinity, minHeight: Theme.control(44))
                .background(selected ? Theme.raised : .clear, in: .rect(cornerRadius: 12, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
