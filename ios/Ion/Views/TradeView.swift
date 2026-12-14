import SwiftUI

struct TradeView: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLimit = false
    /// Open from the private balance, on a fresh address, instead of the vault account.
    @State private var isPrivate = false
    @State private var funding: Decimal = NetworkProfile.current.shield.sizes[0]
    @State private var notionalText = "100"
    @State private var limitText = ""
    @State private var showPicker = false
    @State private var pendingSide: Bool?
    @State private var taps = 0
    @State private var approveError: String?
    @State private var formError: String?
    @FocusState private var focused: Bool

    private static let presets: [Decimal] = [10, 50, 100, 500]

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                content.frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Theme.ground)
        .sheet(isPresented: $showPicker) { MarketPicker().presentationDetents([.large]) }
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
        .onChange(of: model.selectedCoin) { limitText = "" }
        .onChange(of: limitText) { formError = nil }
        .onChange(of: isLimit) { formError = nil }
        .onChange(of: isPrivate) { if isPrivate { isLimit = false }; formError = nil }
    }

    private var content: some View {
        VStack(spacing: 0) {
            header
            hero
            stats
            if let position = model.position(model.selectedCoin) { positionStrip(position).padding(.top, 16) }
            Spacer(minLength: 12)
            if !model.agentApproved && !isPrivate { approvalNotice.padding(.bottom, 10) }
            orderCard
            receiptLine
            actions
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    // MARK: header and price

    private var market: Market? { model.selectedMarket }
    private var mid: Decimal? { model.mids[model.selectedCoin] }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Button { showPicker = true } label: {
                HStack(spacing: 6) {
                    Text(model.selectedCoin).font(Typeface.sans(24, .semibold, relativeTo: .title2))
                    Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.secondary)
                }
                .foregroundStyle(Theme.text)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .accessibilityLabel("Market \(model.selectedCoin). Change market")
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(model.connected ? "Equity" : "Offline")
                    .font(Typeface.sans(12, .medium))
                    .foregroundStyle(model.connected ? Theme.tertiary : Theme.warning)
                Text(Fmt.usd(model.account?.accountValue ?? (model.connected ? 0 : nil)))
                    .font(Typeface.mono(15, .medium))
                    .foregroundStyle(Theme.text)
            }
        }
        .padding(.top, 8)
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(Fmt.price(mid, szDecimals: market?.szDecimals ?? 0))
                .font(Typeface.mono(60, .medium, relativeTo: .largeTitle))
                .tracking(-2.5)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(reduceMotion ? .identity : .numericText(value: NSDecimalNumber(decimal: mid ?? 0).doubleValue))
                .animation(.snappy(duration: 0.25), value: mid)
                .accessibilityLabel("\(model.selectedCoin) price")
                .accessibilityValue(Fmt.price(mid, szDecimals: market?.szDecimals ?? 0))
                .accessibilityIdentifier("price")
            HStack(spacing: 10) {
                if let mid, let prev = model.prevDay[model.selectedCoin], prev > 0 {
                    let change = (mid - prev) / prev
                    Text(Fmt.percent(change))
                        .font(Typeface.mono(15, .medium))
                        .foregroundStyle(Theme.direction(change >= 0))
                    Text("24h").font(Typeface.sans(14)).foregroundStyle(Theme.tertiary)
                }
                if let market {
                    Text("Up to \(market.maxLeverage)x").font(Typeface.sans(14)).foregroundStyle(Theme.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 28)
    }

    /// Live context for the coin on screen: what a trader checks before tapping.
    private var stats: some View {
        let ctx = model.assetContext[model.selectedCoin]
        let szDecimals = market?.szDecimals ?? 0
        return HStack(spacing: 0) {
            fact("Mark", ctx.map { Fmt.price($0.markPx, szDecimals: szDecimals) } ?? Fmt.pending)
            Spacer(minLength: 8)
            fact("Funding 1h", ctx?.funding.map { Fmt.percent($0, fraction: 4) } ?? Fmt.pending)
            Spacer(minLength: 8)
            fact("Open interest", ctx.flatMap { c in c.openInterest.map { Fmt.compactUSD($0 * c.markPx) } } ?? Fmt.pending)
            Spacer(minLength: 8)
            fact("24h volume", ctx?.dayNotionalVolume.map { Fmt.compactUSD($0) } ?? Fmt.pending)
        }
        .padding(.top, 20)
    }

    /// Your position in this coin, closable without leaving the screen.
    private func positionStrip(_ position: Position) -> some View {
        let szDecimals = market?.szDecimals ?? 0
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(position.isLong ? "Long" : "Short") \(Fmt.size(abs(position.size), szDecimals: szDecimals)) \(position.coin)")
                    .font(Typeface.sans(15, .medium))
                    .foregroundStyle(Theme.direction(position.isLong))
                Text("Entry \(Fmt.price(position.entryPx, szDecimals: szDecimals))  PnL \(Fmt.usd(position.unrealizedPnl, signed: true))")
                    .font(Typeface.mono(13))
                    .foregroundStyle(Theme.secondary)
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
            .frame(width: 88)
            .accessibilityIdentifier("closeHere")
        }
        .padding(12)
        .background(Theme.surface, in: .rect(cornerRadius: 20, style: .continuous))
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
            .frame(width: 104)
            .accessibilityIdentifier("approve")
        }
        .padding(12)
        .background(Theme.surface, in: .rect(cornerRadius: 20, style: .continuous))
    }

    // MARK: order card

    private var notional: Decimal? {
        Decimal(string: notionalText.replacingOccurrences(of: ",", with: ""), locale: HLWire.posix)
    }

    private var limitPrice: Decimal? {
        Decimal(string: limitText.replacingOccurrences(of: ",", with: ""), locale: HLWire.posix)
    }

    private var orderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            segmented
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("$").font(Typeface.mono(28, .medium)).foregroundStyle(Theme.tertiary)
                TextField("0", text: $notionalText)
                    .font(Typeface.mono(28, .medium, relativeTo: .title))
                    .foregroundStyle(Theme.text)
                    .keyboardType(.decimalPad)
                    .focused($focused)
                    .accessibilityLabel("Order size in dollars")
                    .accessibilityIdentifier("notional")
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 56)
            .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))

            HStack(spacing: 8) {
                ForEach(Self.presets, id: \.self) { preset in
                    let selected = notional == preset
                    Button { notionalText = HLWire.string(preset); focused = false } label: {
                        Text("$\(HLWire.string(preset))").font(Typeface.mono(15, .medium))
                    }
                    .buttonStyle(FillButtonStyle(fill: selected ? Theme.raised : Theme.well,
                                                 label: selected ? Theme.text : Theme.secondary, height: 44, radius: 12))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("preset\(HLWire.string(preset))")
                }
            }

            privateRow

            if isLimit {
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
                        if let mid { limitText = HLWire.string(HLWire.validPrice(mid, szDecimals: market?.szDecimals ?? 0, isBuy: true)) }
                    }
                    .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 48, radius: Theme.controlRadius))
                    .frame(width: 72)
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }

            facts
        }
        .padding(Theme.inset)
        .padding(.vertical, 4)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
        .animation(.smooth(duration: 0.25), value: isLimit)
        .animation(.smooth(duration: 0.25), value: isPrivate)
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

    private var segmented: some View {
        HStack(spacing: 4) {
            segment("Market", selected: !isLimit) { isLimit = false }
            segment("Limit", selected: isLimit, enabled: !isPrivate) { isLimit = true }
        }
        .padding(4)
        .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
    }

    private func segment(_ title: String, selected: Bool, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Typeface.sans(15, .medium))
                .foregroundStyle(selected ? Theme.text : (enabled ? Theme.secondary : Theme.tertiary))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? Theme.raised : .clear, in: .rect(cornerRadius: 12, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var facts: some View {
        let lev = model.leverage[model.selectedCoin]
        let px = isLimit ? limitPrice : mid
        return HStack(spacing: 0) {
            if isPrivate {
                if let notional, let px, px > 0, let market {
                    fact("Size", "\(Fmt.size(notional / px, szDecimals: market.szDecimals)) \(model.selectedCoin)")
                    Spacer(minLength: 8)
                }
                fact("Funding", Self.fundingLabel(funding))
                Spacer(minLength: 8)
                fact("Private balance", Fmt.usd(shield.balance))
            } else {
                if let notional, let px, px > 0, let market {
                    fact("Size", "\(Fmt.size(notional / px, szDecimals: market.szDecimals)) \(model.selectedCoin)")
                    Spacer(minLength: 8)
                    fact("Margin", lev.map { Fmt.usd(notional / Decimal($0.value)) } ?? Fmt.pending)
                    Spacer(minLength: 8)
                }
                fact("Leverage", lev.map { "\($0.value)x \($0.isCross ? "cross" : "isolated")" } ?? "Not set")
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 4)
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(13, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: receipt and actions

    private var receiptLine: some View {
        ZStack {
            if let formError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 14, weight: .semibold)).accessibilityHidden(true)
                    Text(formError).font(Typeface.sans(14, .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Theme.error)
                .padding(.horizontal, 4)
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
        .frame(minHeight: 44)
        .animation(.snappy(duration: 0.3), value: model.lastReceipt?.id)
        .animation(.smooth(duration: 0.2), value: formError)
        .animation(.smooth(duration: 0.2), value: shield.progress)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            orderButton(isBuy: true)
            orderButton(isBuy: false)
        }
    }

    private func orderButton(isBuy: Bool) -> some View {
        Button {
            // The clock starts here, at the committed tap.
            let tappedAt = ContinuousClock.now
            focused = false
            if isLimit && limitPrice == nil {
                formError = "Enter a limit price, or tap Mid."
                return
            }
            if isPrivate {
                openPrivate(isBuy: isBuy)
                return
            }
            formError = nil
            taps += 1
            pendingSide = isBuy
            let limit = isLimit ? limitPrice : nil
            Task {
                await model.placeOrder(isBuy: isBuy, notional: notional ?? 0, limitPrice: limit, tappedAt: tappedAt)
                pendingSide = nil
            }
        } label: {
            VStack(spacing: 2) {
                Text(isBuy ? "Long" : "Short").font(Typeface.sans(19, .semibold, relativeTo: .headline))
                Text(isPrivate ? "Private" : (isLimit ? "Limit" : "Market")).font(Typeface.sans(12, .medium))
            }
            .opacity(pendingSide == isBuy ? 0 : 1)
            .overlay { if pendingSide == isBuy { ProgressView().tint(Theme.direction(isBuy)) } }
        }
        .buttonStyle(FillButtonStyle(fill: Theme.directionFill(isBuy), label: Theme.direction(isBuy), height: 68, radius: 20))
        .disabled(isPrivate && shield.progress != nil)
        .accessibilityLabel("\(isBuy ? "Long" : "Short"), \(isPrivate ? "private" : (isLimit ? "limit" : "market"))")
        .accessibilityValue(pendingSide == isBuy ? "In progress" : "")
        .accessibilityIdentifier(isBuy ? "long" : "short")
    }

    /// Funds a fresh address from the private balance, then opens there at market. The size check
    /// runs first so a too-small order never spends a funding round trip.
    private func openPrivate(isBuy: Bool) {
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
        let (coin, size) = (model.selectedCoin, funding)
        Task {
            await shield.openPrivate(coin: coin, isBuy: isBuy, notional: notional, funding: size)
            pendingSide = nil
        }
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
        case .success(.filled), .success(.accepted), .success(.resting): Theme.long
        case .success(.rejected): Theme.error
        case .failure(let error): error.ambiguous ? Theme.warning : Theme.error
        }
    }
}
