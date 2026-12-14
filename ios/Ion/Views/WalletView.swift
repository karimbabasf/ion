import SwiftUI

struct WalletView: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @State private var approveError: String?
    @State private var copied: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Wallet")
                        .font(Typeface.sans(30, .semibold, relativeTo: .largeTitle))
                        .tracking(-0.5)
                        .foregroundStyle(Theme.text)
                        .padding(.top, 8)

                    balanceCard
                    depositCard
                    tradingKeyCard
                    PrivateBalanceCard()

                    section("Settings")
                    VStack(spacing: 0) {
                        NavigationLink { LeverageView() } label: { row("slider.horizontal.3", "Leverage per coin", "Set ahead of trades") }
                        NavigationLink { BackupView() } label: { row("icloud", "Backup", "Not set up") }
                    }
                    .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))

                    SafetyStopCard()
                    speedCard
                    NetworkCard()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .refreshable { await shield.refresh() }
            .background(Theme.ground)
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// What the trading account holds, first, as an exchange wallet opens.
    private var balanceCard: some View {
        let account = model.shownAccount
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                label("Trading account")
                Spacer()
                Text("Hyperliquid perps").font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            }
            Text(Fmt.usd(account?.accountValue ?? (model.connected ? 0 : nil)))
                .font(Typeface.mono(36, .medium, relativeTo: .largeTitle))
                .tracking(-1)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityLabel("Equity")
                .accessibilityValue(Fmt.usd(account?.accountValue))
                .accessibilityIdentifier("equity")
            FactRow {
                stat("Available", Fmt.usd(account?.withdrawable), size: 15)
                Spacer()
                stat("Margin used", Fmt.usd(account?.marginUsed), size: 15)
                Spacer()
                stat("Private", shield.isSetUp ? Fmt.usd(shield.balance) : "Off", size: 15)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    /// The vault address is the deposit address: USDC sent to it on Hyperliquid lands here.
    private var depositCard: some View {
        let mainnet = model.network.isMainnet
        return VStack(alignment: .leading, spacing: 10) {
            label("Deposit address")
            addressLine(model.vaultAddress, id: "vault", name: "deposit address", full: true)
            Text(mainnet
                 ? "Send USDC on Hyperliquid to this address from an account you control. This is real money, and this wallet has no backup yet."
                 : "Send testnet USDC on Hyperliquid to this address. The faucet only pays addresses that deposited on mainnet, so claim it there and send it here with a USDC transfer.")
                .font(Typeface.sans(14))
                .foregroundStyle(mainnet ? Theme.warning : Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(VaultKeyStore.usesSecureEnclave
                 ? "Your vault key holds it: sealed by the Secure Enclave, Face ID on every use."
                 : "Simulator: a software key stands in for the Secure Enclave.")
                .font(Typeface.sans(13))
                .foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Link(destination: HLNetwork.current.app) {
                Text(mainnet ? "Open Hyperliquid" : "Open Hyperliquid testnet").font(Typeface.sans(15, .medium))
            }
            .foregroundStyle(Theme.accent)
            .frame(minHeight: 44)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func section(_ title: String) -> some View {
        Text(title)
            .font(Typeface.sans(15, .medium))
            .foregroundStyle(Theme.secondary)
            .padding(.top, 8)
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private var tradingKeyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                label("Trading key")
                Spacer()
                Text(model.agentApproved ? "Approved" : "Not approved")
                    .font(Typeface.sans(13, .medium))
                    .foregroundStyle(model.agentApproved ? Theme.secondary : Theme.warning)
            }
            addressLine(model.fastAddress, id: "fast", name: "trading key address")
            Text("Trades only. Hyperliquid will not let it withdraw or approve other keys. Unlocked once per session.")
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let approveError {
                Text(approveError).font(Typeface.sans(14)).foregroundStyle(Theme.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approveError")
            }
            Button {
                Task { approveError = await model.approveTrading() }
            } label: {
                BusyLabel(text: model.agentApproved ? "Replace with a new key" : "Approve with Face ID",
                          busy: model.inFlight.contains("approve"), tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 48, radius: Theme.controlRadius))
            .accessibilityIdentifier("approveTrading")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var speedCard: some View {
        let times = model.receipts.filter { [.market, .limit, .close].contains($0.kind) }.map(\.latencyMs)
        return VStack(alignment: .leading, spacing: 10) {
            label("Tap to answer, this session")
            HStack {
                stat("p50", Stats.percentile(times, 0.5).map { "\($0) ms" } ?? Fmt.pending)
                Spacer()
                stat("p95", Stats.percentile(times, 0.95).map { "\($0) ms" } ?? Fmt.pending)
                Spacer()
                stat("Orders", "\(times.count)")
            }
        }
        .card()
    }

    private func label(_ text: String) -> some View {
        Text(text).font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
    }

    private func stat(_ label: String, _ value: String, size: CGFloat = 18) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Typeface.sans(12)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(size, .medium)).foregroundStyle(Theme.text).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// `full` shows every character: a deposit address is checked by eye before money is sent.
    private func addressLine(_ address: String?, id: String, name: String, full: Bool = false) -> some View {
        HStack {
            Text(full ? (address ?? Fmt.pending) : Fmt.shortAddress(address))
                .font(Typeface.mono(full ? 15 : 17, .medium))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            Button {
                UIPasteboard.general.string = address
                copied = id
                Task { try? await Task.sleep(for: .seconds(1.5)); if copied == id { copied = nil } }
            } label: {
                Text(copied == id ? "Copied" : "Copy").font(Typeface.sans(14, .medium))
            }
            .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 44, radius: 12))
            .frame(minWidth: 84).fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(copied == id ? "Copied" : "Copy \(name)")
            .disabled(address == nil)
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.secondary).frame(width: 24)
            Text(title).font(Typeface.sans(16, .medium)).foregroundStyle(Theme.text)
            Spacer()
            Text(detail).font(Typeface.sans(14)).foregroundStyle(Theme.tertiary)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.tertiary)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .contentShape(.rect)
    }
}

enum Stats {
    /// Nearest-rank percentile.
    static func percentile(_ values: [Int], _ p: Double) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[max(0, min(sorted.count - 1, rank - 1))]
    }
}
