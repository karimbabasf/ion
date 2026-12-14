import AppKit
import SwiftUI

/// The wallet column: what the trading account holds, where to send money, this Mac's trading key,
/// the private balance, then settings. The cards below the trading key are the phone's own.
struct WalletPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(WindowState.self) private var window

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Wallet")
                    .font(Typeface.sans(22, .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.top, 4)
                    .accessibilityAddTraits(.isHeader)
                BalanceCard()
                DepositCard()
                TradingKeyCard()
                PrivateBalanceCard()
                settings
                SafetyStopCard()
                SpeedCard()
                NetworkCard()
            }
            .padding(12)
        }
        .background(Theme.ground)
        .sheet(item: Bindable(window).walletSheet) { which in
            switch which {
            case .leverage:
                NavigationStack { LeverageView() }
                    .frame(width: 480, height: 580)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { window.walletSheet = nil } } }
            case .backup:
                NavigationStack { BackupView() }
                    .frame(width: 460, height: 520)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { window.walletSheet = nil } } }
            }
        }
    }

    private var settings: some View {
        VStack(spacing: 0) {
            row("slider.horizontal.3", "Leverage per coin", "Set ahead of trades") { window.walletSheet = .leverage }
            row("icloud", "Backup", "Not set up") { window.walletSheet = .backup }
        }
        .padding(4)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    private func row(_ symbol: String, _ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        SettingsRow(symbol: symbol, title: title, detail: detail, action: action)
    }
}

/// A settings line with a hover fill.
private struct SettingsRow: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.secondary).frame(width: 18)
                Text(title).font(Typeface.sans(15, .medium)).foregroundStyle(Theme.text)
                Spacer()
                Text(detail).font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.tertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(hovered ? Theme.raised : .clear, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

/// Equity first, as an exchange wallet opens.
struct BalanceCard: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield

    var body: some View {
        let account = model.shownAccount
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                WalletLabel("Trading account")
                Spacer()
                Text("Hyperliquid perps").font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            }
            Text(Fmt.usd(account?.accountValue ?? (model.connected ? 0 : nil)))
                .font(Typeface.mono(34, .medium))
                .tracking(-0.5)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityLabel("Equity")
                .accessibilityValue(Fmt.usd(account?.accountValue))
                .accessibilityIdentifier("equity")
            HStack(alignment: .top) {
                WalletStat("Available", Fmt.usd(account?.withdrawable))
                Spacer()
                WalletStat("Margin used", Fmt.usd(account?.marginUsed))
                Spacer()
                WalletStat("Private", shield.isSetUp ? Fmt.usd(shield.balance) : "Off")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// The vault address is the deposit address: USDC sent to it on Hyperliquid lands here.
struct DepositCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let mainnet = model.network.isMainnet
        VStack(alignment: .leading, spacing: 8) {
            WalletLabel("Deposit address")
            CopyableAddress(address: model.vaultAddress, name: "deposit address", full: true)
            Text(mainnet
                 ? "Send USDC on Hyperliquid to this address from an account you control. This is real money, and this wallet has no backup yet."
                 : "Send testnet USDC on Hyperliquid to this address. The faucet only pays addresses that deposited on mainnet, so claim it there and send it here with a USDC transfer.")
                .font(Typeface.sans(14))
                .foregroundStyle(mainnet ? Theme.warning : Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(VaultKeyStore.needsBiometry
                 ? "Your vault key holds it: sealed by this Mac's Secure Enclave, Touch ID on every use."
                 : "Your vault key holds it: sealed by this Mac's Secure Enclave, your login password on every use (this Mac has no Touch ID).")
                .font(Typeface.sans(13))
                .foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Link(destination: HLNetwork.current.app) {
                Text(mainnet ? "Open Hyperliquid" : "Open Hyperliquid testnet").font(Typeface.sans(15, .medium))
            }
            .foregroundStyle(Theme.accent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// This Mac's trading key: approved or not, and the Touch ID approval that signs it in.
struct TradingKeyCard: View {
    @Environment(AppModel.self) private var model
    @State private var approveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                WalletLabel("Trading key")
                Spacer()
                Text(model.agentApproved ? "Approved" : "Not approved")
                    .font(Typeface.sans(13, .medium))
                    .foregroundStyle(model.agentApproved ? Theme.secondary : Theme.warning)
            }
            CopyableAddress(address: model.fastAddress, name: "trading key address")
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
                BusyLabel(text: model.agentApproved ? "Replace with a new key" : "Approve with \(ThisDevice.biometry)",
                          busy: model.inFlight.contains("approve"), tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 48, radius: Theme.controlRadius))
            .accessibilityIdentifier("approveTrading")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// Tap-to-answer times for this session's orders.
struct SpeedCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let times = model.receipts.filter { [.market, .limit, .close].contains($0.kind) }.map(\.latencyMs)
        VStack(alignment: .leading, spacing: 8) {
            WalletLabel("Click to answer, this session")
            HStack(alignment: .top) {
                WalletStat("p50", Stats.percentile(times, 0.5).map { "\($0) ms" } ?? Fmt.pending)
                Spacer()
                WalletStat("p95", Stats.percentile(times, 0.95).map { "\($0) ms" } ?? Fmt.pending)
                Spacer()
                WalletStat("Orders", "\(times.count)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

/// An address with a Copy button. `full` shows every character: a deposit address is checked by
/// eye before money is sent.
struct CopyableAddress: View {
    let address: String?
    let name: String
    var full = false
    @State private var copied = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(full ? (address ?? Fmt.pending) : Fmt.shortAddress(address))
                .font(Typeface.mono(15, .medium))
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                guard let address else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address, forType: .string)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            } label: {
                Text(copied ? "Copied" : "Copy")
            }
            .buttonStyle(RowButtonStyle())
            .accessibilityLabel(copied ? "Copied" : "Copy \(name)")
            .disabled(address == nil)
        }
    }
}

struct WalletLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
    }
}

struct WalletStat: View {
    let label: String
    let value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            Text(value).font(Typeface.mono(15, .medium)).foregroundStyle(Theme.text).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}
