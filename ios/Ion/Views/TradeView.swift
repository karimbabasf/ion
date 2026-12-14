import SwiftUI

/// The trade screen in the layout every perps app uses: pair and price pinned on top, the chart and
/// the order ticket in between, and Long and Short pinned above the tab bar.
struct TradeView: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    /// What is typed and the work behind Long and Short, shared with the Mac's order panel.
    @Environment(OrderTicket.self) private var ticket
    @State private var showPicker = false
    @State private var showLeverage = false
    @FocusState private var focused: Bool

    private static let fractions = OrderTicket.fractions

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                content
            }
            // The stop's price field opens under the pinned buttons: bring it up.
            .onChange(of: ticket.stopOn) { _, on in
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
        .sensoryFeedback(.impact(weight: .medium), trigger: ticket.taps)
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
        .modifier(OrderTicketRules(ticket: ticket))
        .sensoryFeedback(.error, trigger: ticket.formError) { _, new in new != nil }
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

    private var market: Market? { ticket.market }
    private var mid: Decimal? { ticket.mid }
    private var szDecimals: Int { ticket.szDecimals }
    private var lev: LeverageSetting? { ticket.lev }
    private var isLimit: Bool { ticket.isLimit }
    private var isPrivate: Bool { ticket.isPrivate }
    private var stopOn: Bool { ticket.stopOn }
    private var funding: Decimal { ticket.funding }
    private var stopNote: OrderTicket.StopNote? { ticket.stopNote }
    private var pendingSide: Bool? { ticket.pendingSide }
    private var formError: String? { ticket.formError }
    private var approveError: String? { ticket.approveError }

    private var chartLines: [ChartLine] { ticket.chartLines }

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
                ticket.taps += 1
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
                Task { await ticket.approve() }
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

    private var notional: Decimal? { ticket.notional }
    private var limitPrice: Decimal? { ticket.limitPrice }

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
            OrderStopRow(isOn: Bindable(ticket).stopOn, priceText: Bindable(ticket).stopText, focused: $focused,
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
            SegmentButton(title: "Market", selected: !isLimit) { ticket.isLimit = false }
            SegmentButton(title: "Limit", selected: isLimit, enabled: !isPrivate) { ticket.isLimit = true }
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
            TextField("Limit price", text: Bindable(ticket).limitText)
                .font(Typeface.mono(20, .medium))
                .foregroundStyle(Theme.text)
                .keyboardType(.decimalPad)
                .focused($focused)
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                .accessibilityLabel("Limit price")
            Button("Mid") { ticket.useMid() }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 48, radius: Theme.controlRadius))
            .frame(minWidth: 72).fixedSize(horizontal: true, vertical: false)
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }

    private var sizeField: some View {
        let px = isLimit ? limitPrice : mid
        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("$").font(Typeface.mono(24, .medium)).foregroundStyle(Theme.tertiary)
            TextField("0", text: Bindable(ticket).notionalText)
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

    private var buyingPower: Decimal? { ticket.buyingPower }

    private func fractionValue(_ percent: Int) -> Decimal? { ticket.fractionValue(percent) }

    private var fractionChips: some View {
        HStack(spacing: 8) {
            ForEach(Self.fractions, id: \.self) { percent in
                let value = fractionValue(percent)
                let selected = value != nil && notional == value
                Button {
                    if let value { ticket.notionalText = HLWire.string(value); focused = false }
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
                fact("Margin", ticket.margin)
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
            Toggle(isOn: Bindable(ticket).isPrivate) {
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
                            Button { ticket.funding = size } label: {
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

    private static func fundingLabel(_ size: Decimal) -> String { OrderTicket.fundingLabel(size) }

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
        ticket.send(isBuy: isBuy, tappedAt: tappedAt)
    }

    /// Why the hidden stop cannot be used on this market, or nil.
    private var stopUnavailable: String? { ticket.stopUnavailable }
}
