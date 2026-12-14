import SwiftUI

/// The private balance on the Wallet tab: set it up once, then deposit, withdraw and read it.
struct PrivateBalanceCard: View {
    @Environment(ShieldModel.self) private var shield
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var transfer: ShieldTransferSheet.Mode?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Private balance").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
                Spacer()
                if shield.isAvailable {
                    Text("Solana \(NetworkProfile.current.solanaCluster)").font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
                }
            }
            if !shield.isAvailable {
                Text("\(ShieldModel.offMessage) Private trades need Ion Shield on Solana mainnet, which is not deployed.")
                    .font(Typeface.sans(14))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("shieldOff")
            } else if shield.isSetUp { ready } else { notSetUp }
            ShieldStatusLine()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .sheet(item: $transfer) { ShieldTransferSheet(mode: $0) }
        .task { await shield.refresh() }
    }

    private var notSetUp: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trade from fresh addresses nobody can link to this wallet. Deposits are public; what you hold after that is encrypted.")
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await shield.setUp() }
            } label: {
                BusyLabel(text: "Set up private balance", busy: shield.progress != nil, tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 48, radius: Theme.controlRadius))
            .disabled(shield.progress != nil)
            .accessibilityIdentifier("setUpPrivate")
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Fmt.usd(shield.balance))
                .font(Typeface.mono(34, .medium, relativeTo: .largeTitle))
                .tracking(-1)
                .foregroundStyle(Theme.text)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(.snappy(duration: 0.25), value: shield.balance)
                .accessibilityLabel(Fmt.usd(shield.balance))
                .accessibilityIdentifier("privateBalance")
            if shield.unreadCredits {
                Text("Funds are on their way in. They show here within a minute or two.")
                    .font(Typeface.sans(13))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button { transfer = .deposit } label: { Text("Deposit") }
                    .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 48, radius: Theme.controlRadius))
                    .accessibilityIdentifier("deposit")
                Button { transfer = .withdraw } label: { Text("Withdraw") }
                    .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 48, radius: Theme.controlRadius))
                    .disabled((shield.balance ?? 0) <= 0)
                    .accessibilityIdentifier("withdraw")
            }
            .disabled(shield.progress != nil)
            if let sent = shield.lastWithdrawal {
                Text(sent)
                    .font(Typeface.sans(13))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("lastWithdrawal")
            }
        }
    }
}

/// What a Shield action is doing right now, or why the last one failed.
struct ShieldStatusLine: View {
    @Environment(ShieldModel.self) private var shield

    var body: some View {
        Group {
            if let progress = shield.progress {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small).tint(Theme.secondary)
                    Text(progress).font(Typeface.sans(14)).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("shieldProgress")
            } else if let error = shield.lastError {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 13, weight: .semibold)).accessibilityHidden(true)
                    Text(error).font(Typeface.sans(14, .medium)).fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Theme.error)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("shieldError")
            }
        }
        .animation(.smooth(duration: 0.2), value: shield.progress)
    }
}

/// Deposit test USDC into the pool, or withdraw to a fresh address.
struct ShieldTransferSheet: View {
    enum Mode: String, Identifiable {
        case deposit, withdraw
        var id: Self { self }
    }

    @Environment(ShieldModel.self) private var shield
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let mode: Mode
    @State private var amountText = ""
    @State private var formError: String?
    @State private var running = false
    @FocusState private var focused: Bool

    private var amount: Decimal? { AddStopSheet.parse(amountText) }
    private var title: String { mode == .deposit ? "Deposit" : "Withdraw" }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if mode == .deposit { walletCard }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Amount").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("$").font(Typeface.mono(26, .medium)).foregroundStyle(Theme.tertiary)
                            TextField("0", text: $amountText)
                                .font(Typeface.mono(26, .medium, relativeTo: .title))
                                .foregroundStyle(Theme.text)
                                #if os(iOS)
                                .keyboardType(.decimalPad)
                                #endif
                                .focused($focused)
                                .accessibilityLabel("Amount in USDC")
                                .accessibilityIdentifier("transferAmount")
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: Theme.control(56))
                        .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                        Text(mode == .deposit
                             ? "In your devnet wallet: \(Fmt.usd(shield.walletBalance))"
                             : "Private balance: \(Fmt.usd(shield.balance))")
                            .font(Typeface.mono(13))
                            .foregroundStyle(Theme.tertiary)
                            .padding(.horizontal, 4)
                    }

                    if let formError {
                        Text(formError).font(Typeface.sans(14, .medium)).foregroundStyle(Theme.error)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ShieldStatusLine()
                    }

                    Button(action: confirm) {
                        BusyLabel(text: title, busy: running, tint: Theme.accent)
                    }
                    .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 52, radius: Theme.controlRadius))
                    .disabled(shield.progress != nil)
                    .accessibilityIdentifier("confirmTransfer")

                    Text(mode == .deposit
                         ? "Deposits are public on Solana. Once in the pool, your balance is encrypted and only this \(ThisDevice.name) can read it."
                         : "Goes to a new Solana address only this \(ThisDevice.name) holds, so it does not link back to your deposits.")
                        .font(Typeface.sans(13))
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(Theme.space(20))
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .background(Theme.ground)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.font(Typeface.sans(16))
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = false }.font(Typeface.sans(16, .semibold))
                }
            }
        }
        .presentationDetents([.large])
        .presentationBackground(Theme.ground)
        .onChange(of: amountText) { formError = nil }
        .task { if mode == .deposit { await shield.refreshWallet() } }
    }

    private var walletCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Test USDC in your devnet wallet").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
            Text(Fmt.usd(shield.walletBalance))
                .font(Typeface.mono(22, .medium))
                .foregroundStyle(Theme.text)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(.snappy(duration: 0.25), value: shield.walletBalance)
                .accessibilityLabel(Fmt.usd(shield.walletBalance))
                .accessibilityIdentifier("walletUSDC")
            Button {
                Task { await shield.getTestUSDC() }
            } label: {
                Text("Get 1,000 test USDC")
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
            .disabled(shield.progress != nil)
            .accessibilityIdentifier("getTestUSDC")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func confirm() {
        focused = false
        guard let amount, amount > 0 else { formError = "Enter an amount."; return }
        if mode == .deposit, let held = shield.walletBalance, amount > held {
            formError = "That is more than your devnet wallet holds. Get test USDC first."
            return
        }
        if mode == .withdraw, let balance = shield.balance, amount > balance {
            formError = "That is more than your private balance."
            return
        }
        running = true
        Task {
            if mode == .deposit { await shield.deposit(amount) } else { await shield.withdraw(amount) }
            running = false
            if shield.lastError == nil { dismiss() }
        }
    }
}

/// How far beyond the hidden trigger the public safety stop sits while a hidden stop-loss is sealing.
struct SafetyStopCard: View {
    @Environment(StopsModel.self) private var stops

    var body: some View {
        let percent = Binding<Int>(
            get: { NSDecimalNumber(decimal: stops.disasterDistance * 100).intValue },
            set: { stops.disasterDistance = Decimal($0) / 100 }
        )
        VStack(alignment: .leading, spacing: 8) {
            if !stops.isAvailable {
                Text("Hidden stops").font(Typeface.sans(16, .medium)).foregroundStyle(Theme.text)
                Text("\(StopsModel.offMessage) A position here has no hidden or safety stop; close it from Positions.")
                    .font(Typeface.sans(14))
                    .foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("stopsOffCard")
            } else {
                Stepper(value: percent, in: 1...10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Safety stop distance").font(Typeface.sans(16, .medium)).foregroundStyle(Theme.text)
                        Text("\(percent.wrappedValue)% beyond your stop").font(Typeface.mono(14)).foregroundStyle(Theme.secondary)
                    }
                    // The Mac's stepper hugs its label; full width puts it on the trailing edge, as on iOS.
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityIdentifier("safetyDistance")
                Text("A public stop-loss guards each new hidden stop until its seal confirms, then it is removed.")
                    .font(Typeface.sans(13))
                    .foregroundStyle(Theme.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// Marks a position opened from the private balance. Text, not a pill.
struct PrivateTag: View {
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold))
            Text("Private").font(Typeface.sans(13, .medium))
        }
        .foregroundStyle(Theme.text)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Private")
        .accessibilityIdentifier("privateTag")
    }
}

/// A private position: the live card once it is open on Hyperliquid, otherwise its stage in
/// words and a way to send the funds back.
struct PrivatePositionCard: View {
    @Environment(ShieldModel.self) private var shield
    @Environment(StopsModel.self) private var stops
    let item: PrivatePosition
    @State private var returning = false

    var body: some View {
        if item.stage == .open, let live = shield.live[item.id] {
            PositionCard(position: live, account: .shielded(item.id))
        } else {
            stageCard
        }
    }

    private var stage: String {
        switch item.stage {
        case .funding: "Asking the pool for \(Fmt.usd(item.funding))"
        case .waitingForFunds: "Waiting for the pool's next batch"
        case .returning: "Returning funds to your private balance"
        case .open, .done: "No open position. Send the funds back to your private balance."
        }
    }

    private var stageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.coin).font(Typeface.sans(19, .semibold)).foregroundStyle(Theme.text)
                SideBadge(isLong: item.isLong)
                PrivateTag()
                Spacer()
                Text(Fmt.usd(shield.equity[item.id] ?? item.funding)).font(Typeface.mono(17, .medium)).foregroundStyle(Theme.text)
            }
            Text(stage)
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("privateStage")
            HiddenStopList(list: stops.stops(for: .shielded(item.id), coin: item.coin))
            if item.stage != .funding || shield.progress == nil {
                Button {
                    returning = true
                    Task { await shield.closePrivate(item.id); returning = false }
                } label: {
                    BusyLabel(text: "Return funds", busy: returning)
                }
                .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: Theme.controlRadius))
                .disabled(shield.progress != nil)
                .accessibilityIdentifier("closePrivate")
            }
        }
        .padding(Theme.inset + 6)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}
