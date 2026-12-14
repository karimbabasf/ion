import SwiftUI

/// The trade screen in the layout every perps app uses: pair and price pinned on top, the chart and
/// the order ticket in between, and Long and Short pinned above the tab bar.
struct TradeView: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var isLimit = false
    /// Open from the private balance, on a fresh address, instead of the vault account.
    @State private var isPrivate = false
    @State private var funding: Decimal = NetworkProfile.current.shield.sizes[0]
    @State private var notionalText = "100"
    @State private var limitText = ""
    @State private var stopOn = false
    @State private var stopText = ""
    @State private var stopNote: StopNote?
    @State private var showPicker = false
    @State private var showLeverage = false
    @State private var pendingSide: Bool?
    @State private var taps = 0
    @State private var approveError: String?
    @State private var formError: String?
    @FocusState private var focused: Bool

    /// What happened to the hidden stop sent with the last order.
    enum StopNote: Equatable {
        case working(String), done(String), failed(String)
    }

    private static let fractions = [25, 50, 75, 100]

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                content
            }
            // The stop's price field opens under the pinned buttons: bring it up.
            .onChange(of: stopOn) { _, on in
                guard on else { return }
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { scroller.scrollTo("orderStop", anchor: .center) }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // Pair and price stay on screen while the ticket scrolls, as on every perps app. At
        // accessibility text sizes the header is too tall to pin, so it scrolls with the rest.
        .safeAreaInset(edge: .top, spacing: 0) {
            if !typeSize.isAccessibilitySize {
                MarketBar { showPicker = true }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                    .background(Theme.ground)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
        .background(Theme.ground)
        .sheet(isPresented: $showPicker) { MarketPicker().presentationDetents([.large]) }
        .sheet(isPresented: $showLeverage) { leverageSheet }
        .sensoryFeedback(.impact(weight: .medium), trigger: taps)
        .sensoryFeedback(trigger: model.lastReceipt?.id) { _, _ in
            guard let receipt = model.lastReceipt else { return nil }
            if case .success(.filled) = receipt.outcome { return .success }
            if case .success(.resting) = receipt.outcome { return .success }
            return .error
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focused = false }.font(Typeface.sans(16, .semibold))
            }
        }
        .onChange(of: model.selectedCoin) { limitText = ""; stopText = ""; stopNote = nil }
        .onChange(of: formError) { _, error in
            // The refusal shows in the action bar; say it to VoiceOver too.
            if let error { AccessibilityNotification.Announcement(error).post() }
        }
        .sensoryFeedback(.error, trigger: formError) { _, new in new != nil }
        .onChange(of: limitText) { formError = nil }
        .onChange(of: stopText) { formError = nil }
        .onChange(of: stopOn) { formError = nil }
        .onChange(of: isLimit) { formError = nil }
        .onChange(of: isPrivate) { if isPrivate { isLimit = false }; formError = nil }
        .onChange(of: stopUnavailable) { if stopUnavailable != nil { stopOn = false } }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if typeSize.isAccessibilitySize { MarketBar { showPicker = true }.padding(.bottom, 8) }
            PriceChart(coin: model.selectedCoin, szDecimals: szDecimals, mid: mid, lines: chartLines)
            if let position = model.shownPosition(model.selectedCoin) { positionStrip(position).padding(.top, 10) }
            if !model.agentApproved && !isPrivate { approvalNotice.padding(.top, 10) }
            orderCard.padding(.top, 12)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    // MARK: market

    private var market: Market? { model.selectedMarket }
    private var mid: Decimal? { model.mids[model.selectedCoin] }
    private var szDecimals: Int { market?.szDecimals ?? 0 }
    private var lev: LeverageSetting? { model.leverage[model.selectedCoin] }

    /// Your entry, your hidden stops and the stop on the order being set up, drawn on the chart.
    private var chartLines: [ChartLine] {
        let coin = model.selectedCoin
        var lines: [ChartLine] = []
        if let position = model.shownPosition(coin) {
            lines.append(ChartLine(id: "entry", kind: .entry, price: position.entryPx, label: "Entry"))
        }
        for stop in stops.shownStops(for: .main, coin: coin, mids: model.mids) where stop.phase != .fired && stop.phase != .failed {
            lines.append(ChartLine(id: stop.id, kind: .hiddenStop, price: stop.trigger,
                                   label: stop.kind == .stopLoss ? "Hidden stop" : "Hidden take-profit"))
        }
        if stopOn, let trigger = AddStopSheet.parse(stopText), trigger > 0 {
            lines.append(ChartLine(id: "pending", kind: .pendingStop, price: trigger, label: "Stop on this order"))
        }
        return lines
    }

    /// Your position in this coin, closable without leaving the screen.
    private func positionStrip(_ position: Position) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(position.isLong ? "Long" : "Short") \(Fmt.size(abs(position.size), szDecimals: szDecimals)) \(position.coin)")
                    .font(Typeface.sans(15, .medium))
                    .foregroundStyle(Theme.direction(position.isLong))
                HStack(spacing: 10) {
                    Text("Entry \(Fmt.price(position.entryPx, szDecimals: szDecimals))")
                        .foregroundStyle(Theme.secondary)
                    Text("PnL \(Fmt.usd(position.unrealizedPnl, signed: true))")
                        .foregroundStyle(Theme.direction(position.unrealizedPnl >= 0))
                }
                .font(Typeface.mono(13))
            }
            Spacer(minLength: 8)
            Button {
                let tappedAt = ContinuousClock.now
                taps += 1
                Task { await model.close(position, tappedAt: tappedAt) }
            } label: {
                BusyLabel(text: "Close", busy: model.inFlight.contains(AppModel.closeKey(position.coin, .main)))
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
            .frame(minWidth: 88).fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("closeHere")
        }
        .padding(12)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    // MARK: approval

    private var approvalNotice: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Trading key not approved").font(Typeface.sans(15, .medium)).foregroundStyle(Theme.text)
                Text(approveError ?? "Hyperliquid rejects orders until your vault approves it.")
                    .font(Typeface.sans(13))
                    .foregroundStyle(approveError == nil ? Theme.secondary : Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approveMessage")
            }
            Spacer(minLength: 8)
            Button {
                Task { approveError = await model.approveTrading() }
            } label: {
                BusyLabel(text: "Approve", busy: model.inFlight.contains("approve"), tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 44, radius: 12))
            .frame(minWidth: 104).fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("approve")
        }
        .padding(12)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    // MARK: order ticket

    private var notional: Decimal? { AddStopSheet.parse(notionalText) }
    private var limitPrice: Decimal? { AddStopSheet.parse(limitText) }

    private var orderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                segmented
                leverageChip
            }
            if isLimit { limitRow }
            sizeField
            fractionChips
            facts
            OrderStopRow(isOn: $stopOn, priceText: $stopText, focused: $focused,
                         reference: isLimit ? limitPrice : mid, unavailable: stopUnavailable)
                .id("orderStop")
            privateRow
        }
        .padding(Theme.inset)
        .padding(.vertical, 4)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: isLimit)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: isPrivate)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: stopOn)
    }

    private var segmented: some View {
        HStack(spacing: 4) {
            SegmentButton(title: "Market", selected: !isLimit) { isLimit = false }
            SegmentButton(title: "Limit", selected: isLimit, enabled: !isPrivate) { isLimit = true }
        }
        .padding(4)
        .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
    }

    /// Opens the leverage editor for this coin. A private order trades from a fresh address, so
    /// the vault's setting does not apply to it.
    private var leverageChip: some View {
        Button { showLeverage = true } label: {
            HStack(spacing: 5) {
                if let lev {
                    Text("\(lev.value)x").font(Typeface.mono(15, .medium))
                    Text(lev.isCross ? "Cross" : "Isolated").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.secondary)
                } else {
                    Text("Leverage").font(Typeface.sans(14, .medium))
                }
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.tertiary)
            }
        }
        .buttonStyle(FillButtonStyle(fill: Theme.well, label: Theme.text, height: 52, radius: Theme.controlRadius))
        .frame(minWidth: 132).fixedSize(horizontal: true, vertical: false)
        .disabled(isPrivate || market == nil)
        .accessibilityLabel(lev.map { "Leverage \($0.value)x \($0.isCross ? "cross" : "isolated")" } ?? "Leverage")
        .accessibilityHint("Change leverage for \(model.selectedCoin)")
        .accessibilityIdentifier("leverageChip")
    }

    private var limitRow: some View {
        HStack(spacing: 8) {
            TextField("Limit price", text: $limitText)
                .font(Typeface.mono(20, .medium))
                .foregroundStyle(Theme.text)
                .keyboardType(.decimalPad)
                .focused($focused)
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                .accessibilityLabel("Limit price")
            Button("Mid") {
                if let mid { limitText = HLWire.string(HLWire.validPrice(mid, szDecimals: szDecimals, isBuy: true)) }
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 48, radius: Theme.controlRadius))
            .frame(minWidth: 72).fixedSize(horizontal: true, vertical: false)
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }

    private var sizeField: some View {
        let px = isLimit ? limitPrice : mid
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("$").font(Typeface.mono(24, .medium)).foregroundStyle(Theme.tertiary)
            TextField("0", text: $notionalText)
                .font(Typeface.mono(24, .medium, relativeTo: .title2))
                .foregroundStyle(Theme.text)
                .keyboardType(.decimalPad)
                .focused($focused)
                .accessibilityLabel("Order size in dollars")
                .accessibilityIdentifier("notional")
            if let notional, let px, px > 0 {
                Text("≈ \(Fmt.size(notional / px, szDecimals: szDecimals)) \(model.selectedCoin)")
                    .font(Typeface.mono(13))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
    }

    /// What 100% buys: the vault's free margin times this coin's leverage, or the private funding.
    private var buyingPower: Decimal? {
        if isPrivate { return funding }
        guard let free = model.shownAccount?.withdrawable else { return nil }
        return free * Decimal(lev?.value ?? 1)
    }

    private func fractionValue(_ percent: Int) -> Decimal? {
        guard let base = buyingPower else { return nil }
        let value = HLWire.round(base * Decimal(percent) / 100, scale: 2, mode: .down)
        return value > 0 ? value : nil
    }

    private var fractionChips: some View {
        HStack(spacing: 8) {
            ForEach(Self.fractions, id: \.self) { percent in
                let value = fractionValue(percent)
                let selected = value != nil && notional == value
                Button {
                    if let value { notionalText = HLWire.string(value); focused = false }
                } label: {
                    Text("\(percent)%").font(Typeface.mono(14, .medium))
                }
                .buttonStyle(FillButtonStyle(fill: selected ? Theme.raised : Theme.well,
                                             label: selected ? Theme.text : Theme.secondary, height: 44, radius: 12,
                                             disabledFill: Theme.well))
                .disabled(value == nil)
                .accessibilityLabel("\(percent) percent of \(isPrivate ? "the funding" : "buying power")")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("fraction\(percent)")
            }
        }
    }

    private var facts: some View {
        FactRow {
            if isPrivate {
                fact("Funding", Self.fundingLabel(funding))
                Spacer(minLength: 8)
                fact("Private balance", Fmt.usd(shield.balance))
            } else {
                fact("Available", Fmt.usd(model.shownAccount?.withdrawable ?? (model.connected ? 0 : nil)))
                Spacer(minLength: 8)
                fact("Margin", notional.flatMap { n in lev.map { Fmt.usd(n / Decimal($0.value)) } } ?? Fmt.pending)
                Spacer(minLength: 8)
                fact("Buying power", Fmt.usd(buyingPower))
            }
        }
        .padding(.horizontal, 6)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(13, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// The private switch and, when on, the funding size. Sizes above the private balance are off.
    private var privateRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $isPrivate) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Private").font(Typeface.sans(15, .medium)).foregroundStyle(Theme.text)
                    Text(!shield.isAvailable ? "Not live on mainnet yet"
                         : shield.isSetUp ? "From your private balance, on a fresh address" : "Set up a private balance on the Wallet tab first")
                        .font(Typeface.sans(12))
                        .foregroundStyle(Theme.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(Theme.accent)
            .disabled(!shield.isSetUp)
            .padding(.horizontal, 6)
            .accessibilityIdentifier("privateSwitch")

            if isPrivate {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Funding for the fresh address")
                        .font(Typeface.sans(12))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, 6)
                    HStack(spacing: 8) {
                        ForEach(NetworkProfile.current.shield.sizes, id: \.self) { size in
                            let selected = funding == size
                            Button { funding = size } label: {
                                Text(Self.fundingLabel(size)).font(Typeface.mono(15, .medium))
                            }
                            .buttonStyle(FillButtonStyle(fill: selected ? Theme.raised : Theme.well,
                                                         label: selected ? Theme.text : Theme.secondary, height: 44, radius: 12))
                            .disabled(size > (shield.balance ?? 0))
                            .accessibilityLabel("Fund with \(Self.fundingLabel(size))")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("funding\(HLWire.string(size))")
                        }
                    }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private static func fundingLabel(_ size: Decimal) -> String {
        "$" + size.formatted(.number.grouping(.automatic).locale(Fmt.display))
    }

    @ViewBuilder
    private var leverageSheet: some View {
        if let market {
            NavigationStack {
                LeverageEditor(market: market)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showLeverage = false }.font(Typeface.sans(16))
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(Theme.ground)
        }
    }

    // MARK: receipt and actions

    private var actionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            receiptLine
            if let stopNote { StopNoteLine(note: stopNote) }
            HStack(spacing: 10) {
                orderButton(isBuy: true)
                orderButton(isBuy: false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(Theme.ground)
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: stopNote)
    }

    private var receiptLine: some View {
        ZStack {
            if let formError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 14, weight: .semibold)).accessibilityHidden(true)
                    Text(formError).font(Typeface.sans(14, .medium)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.error)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("formError")
                .transition(.opacity)
            } else if isPrivate && (shield.progress != nil || shield.lastError != nil) {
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
        .animation(.smooth(duration: 0.2), value: formError)
        .animation(.smooth(duration: 0.2), value: shield.progress)
    }

    private func orderButton(isBuy: Bool) -> some View {
        Button { tap(isBuy: isBuy) } label: {
            VStack(spacing: 1) {
                Text(isBuy ? "Long" : "Short").font(Typeface.sans(18, .semibold, relativeTo: .headline))
                Text(isPrivate ? "Private" : (isLimit ? "Limit" : "Market")).font(Typeface.sans(12, .medium))
            }
            .opacity(pendingSide == isBuy ? 0 : 1)
            .overlay { if pendingSide == isBuy { ProgressView().tint(Theme.direction(isBuy)) } }
        }
        .buttonStyle(FillButtonStyle(fill: Theme.directionFill(isBuy), label: Theme.direction(isBuy), height: 58, radius: 18))
        .disabled(isPrivate && shield.progress != nil)
        .accessibilityLabel("\(isBuy ? "Long" : "Short"), \(isPrivate ? "private" : (isLimit ? "limit" : "market"))\(stopOn ? ", with hidden stop" : "")")
        .accessibilityValue(pendingSide == isBuy ? "In progress" : "")
        .accessibilityIdentifier(isBuy ? "long" : "short")
    }

    // MARK: sending

    private func tap(isBuy: Bool) {
        // The clock starts here, at the committed tap.
        let tappedAt = ContinuousClock.now
        focused = false
        if isLimit && limitPrice == nil {
            formError = "Enter a limit price, or tap Mid."
            return
        }
        let stop: PendingStop?
        switch checkedStop(isBuy: isBuy) {
        case .invalid: return
        case .off: stop = nil
        case .trigger(let trigger):
            // Named now: the note can land after you have moved to another coin.
            stop = PendingStop(trigger: trigger, name: "\(model.selectedCoin) hidden stop at \(Fmt.price(trigger, szDecimals: szDecimals))")
        }
        stopNote = nil
        if isPrivate {
            openPrivate(isBuy: isBuy, stop: stop)
            return
        }
        formError = nil
        taps += 1
        pendingSide = isBuy
        let (coin, amount, limit) = (model.selectedCoin, notional ?? 0, isLimit ? limitPrice : nil)
        Task {
            await model.placeOrder(isBuy: isBuy, notional: amount, limitPrice: limit, tappedAt: tappedAt, coin: coin)
            pendingSide = nil
            if let stop { await armAfterFill(stop, coin: coin, isBuy: isBuy) }
        }
    }

    private struct PendingStop {
        let trigger: Decimal
        /// "BTC hidden stop at 47,077", for the note under the receipt.
        let name: String
    }

    /// Why the hidden stop cannot be used on this market, or nil.
    private var stopUnavailable: String? {
        if !stops.isAvailable { return StopsModel.offMessage }
        if IonConfig.Stops.coinIndex[model.selectedCoin] == nil { return "Hidden stops cover BTC, ETH, SOL and HYPE for now." }
        return nil
    }

    private enum StopCheck { case off, trigger(Decimal), invalid }

    /// The hidden stop's trigger, checked before the order goes out so a bad stop never leaves a
    /// position unguarded. `.invalid` puts the reason on screen.
    private func checkedStop(isBuy: Bool) -> StopCheck {
        guard stopOn else { return .off }
        if let stopUnavailable { formError = stopUnavailable; return .invalid }
        guard let trigger = AddStopSheet.parse(stopText), trigger > 0 else {
            formError = "Enter a hidden stop price, or turn it off."
            return .invalid
        }
        guard let reference = isLimit ? limitPrice : mid else {
            formError = "No \(model.selectedCoin) price yet. Wait a moment, then tap again."
            return .invalid
        }
        if isBuy && trigger >= reference {
            formError = "A long's stop goes below the price. Lower it, or tap Short."
            return .invalid
        }
        if !isBuy && trigger <= reference {
            formError = "A short's stop goes above the price. Raise it, or tap Long."
            return .invalid
        }
        return .trigger(trigger)
    }

    /// Funds a fresh address from the private balance, then opens there at market. The size check
    /// runs first so a too-small order never spends a funding round trip.
    private func openPrivate(isBuy: Bool, stop: PendingStop?) {
        guard let notional, notional >= HLWire.minimumNotional else {
            formError = HLWireError.belowMinimumNotional.errorDescription
            return
        }
        guard funding <= (shield.balance ?? 0) else {
            formError = "Your private balance is below \(Self.fundingLabel(funding)). Deposit on the Wallet tab."
            return
        }
        formError = nil
        taps += 1
        pendingSide = isBuy
        let (coin, size, started) = (model.selectedCoin, funding, Date.now)
        Task {
            await shield.openPrivate(coin: coin, isBuy: isBuy, notional: notional, funding: size)
            pendingSide = nil
            if let stop { await armAfterPrivateOpen(stop, coin: coin, isBuy: isBuy, since: started) }
        }
    }

    /// After a vault fill: waits for the position on the account feed, then seals the stop over
    /// the whole position. A resting limit has nothing to guard yet.
    private func armAfterFill(_ stop: PendingStop, coin: String, isBuy: Bool) async {
        guard let receipt = model.lastReceipt, receipt.coin == coin, receipt.kind != .close else { return }
        switch receipt.outcome {
        case .success(.filled): break
        case .success(.resting):
            stopNote = .failed("The order is resting, so the \(stop.name) is not set. Add it from Positions once it fills.")
            return
        default:
            return // the receipt already says why
        }
        stopNote = .working("Sealing the \(stop.name)")
        var position: Position?
        for _ in 0..<40 {
            if let live = model.position(coin), live.isLong == isBuy { position = live; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let position else {
            // The fill can shrink or close a position on the other side: then there is nothing to guard.
            if let other = model.position(coin) {
                stopNote = .failed("That fill reduced your \(coin) \(other.isLong ? "long" : "short"), so the \(stop.name) is not set.")
            } else {
                stopNote = .failed("No open \(coin) position showed up, so the \(stop.name) is not set. Add it from Positions.")
            }
            return
        }
        await seal(stop, on: position, account: .main)
    }

    private func armAfterPrivateOpen(_ stop: PendingStop, coin: String, isBuy: Bool, since: Date) async {
        // A failed funding leaves no open position; the status line already says why.
        guard let item = shield.positions.first(where: { $0.coin == coin && $0.isLong == isBuy && $0.createdAt >= since && $0.stage == .open })
        else { return }
        stopNote = .working("Sealing the \(stop.name)")
        var position: Position?
        for _ in 0..<40 {
            if let live = shield.live[item.id], live.isLong == isBuy { position = live; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let position else {
            stopNote = .failed("The private \(coin) position has not shown yet, so the \(stop.name) is not set. Add it from Positions.")
            return
        }
        await seal(stop, on: position, account: .shielded(item.id))
    }

    private func seal(_ stop: PendingStop, on position: Position, account: TradingAccount) async {
        if let error = await stops.add(position: position, account: account, kind: .stopLoss, trigger: stop.trigger, size: abs(position.size)) {
            stopNote = .failed("The \(stop.name) is not set: \(error)")
        } else {
            stopNote = .done("The \(stop.name) is set. Positions shows its state.")
        }
    }
}

/// One line under the receipt for the hidden stop sent with the last order.
struct StopNoteLine: View {
    let note: TradeView.StopNote

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch note {
            case .working(let text):
                ProgressView().controlSize(.mini).tint(Theme.secondary)
                Text(text).foregroundStyle(Theme.secondary)
            case .done(let text):
                Image(systemName: "lock.fill").font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                Text(text)
            case .failed(let text):
                Image(systemName: "exclamationmark.circle").font(.system(size: 13, weight: .semibold)).accessibilityHidden(true)
                Text(text).foregroundStyle(Theme.error)
            }
        }
        .font(Typeface.sans(13, .medium))
        .foregroundStyle(Theme.text)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("stopNote")
    }
}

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
