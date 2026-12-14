import SwiftUI

/// "MAINNET, real money" at the top of every tab on mainnet. Text in the warning token, no pill,
/// no glow. Testnet shows nothing here: its screens already say testnet where money is mentioned.
struct NetworkBanner: View {
    var network: IonNetwork = .current

    var body: some View {
        if network.isMainnet {
            Text("MAINNET, real money")
                .font(Typeface.mono(12, .medium))
                .tracking(1.2)
                .foregroundStyle(Theme.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
                .background(Theme.ground)
                .accessibilityLabel("Mainnet, real money")
                .accessibilityIdentifier("networkBanner")
        }
    }
}

extension View {
    /// Pins the network banner above the content, inside the safe area.
    func networkBanner() -> some View {
        safeAreaInset(edge: .top, spacing: 0) { NetworkBanner() }
    }
}

/// The network this install runs on, and the way to switch. Two taps in the card, no system
/// alert: the second one says what changes before anything does.
struct NetworkCard: View {
    @Environment(AppModel.self) private var model
    @State private var confirming = false

    private var network: IonNetwork { model.network }
    private var other: IonNetwork { network.isMainnet ? .testnet : .mainnet }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Network").font(Typeface.sans(13, .medium)).foregroundStyle(Theme.tertiary)
                Spacer()
                Text(network.isMainnet ? "Mainnet, real money" : "Testnet, no real money")
                    .font(Typeface.sans(13, .medium))
                    .foregroundStyle(network.isMainnet ? Theme.warning : Theme.secondary)
                    .accessibilityIdentifier("networkName")
            }
            Text(network.isMainnet
                 ? "Hyperliquid mainnet. Orders here trade real USDC."
                 : "Hyperliquid testnet and Solana devnet. Nothing here is real money.")
                .font(Typeface.sans(14))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if confirming {
                Text(other.isMainnet
                     ? "Mainnet trades real money. It gets its own wallet: new keys, nothing shared with testnet, and no backup yet. Ion stops now; open it again to finish."
                     : "Your mainnet wallet stays on this \(ThisDevice.name). Ion stops now; open it again to finish on testnet.")
                    .font(Typeface.sans(14, .medium))
                    .foregroundStyle(other.isMainnet ? Theme.warning : Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("switchNetworkWarning")
                HStack(spacing: 8) {
                    Button("Cancel") { confirming = false }
                        .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 48, radius: Theme.controlRadius))
                    Button("Switch to \(other.name.lowercased())") {
                        Task { await model.switchNetwork(to: other) }
                    }
                    .buttonStyle(FillButtonStyle(fill: other.isMainnet ? Theme.warningFill : Theme.accentFill,
                                                 label: other.isMainnet ? Theme.warning : Theme.accent,
                                                 height: 48, radius: Theme.controlRadius))
                    .disabled(!model.canSwitchNetwork)
                    .accessibilityIdentifier("confirmSwitchNetwork")
                }
            } else {
                Button("Switch to \(other.name.lowercased())") { confirming = true }
                    .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 48, radius: Theme.controlRadius))
                    .disabled(!model.canSwitchNetwork)
                    .accessibilityIdentifier("switchNetwork")
                if !model.canSwitchNetwork {
                    Text("Wait for the running order or transfer to finish.")
                        .font(Typeface.sans(13))
                        .foregroundStyle(Theme.tertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .animation(.smooth(duration: 0.2), value: confirming)
    }
}

/// Full screen after a switch: this process has stopped (socket closed, keys dropped) and the
/// next launch opens on the chosen network. Ion never quits itself.
struct SwitchingView: View {
    let next: IonNetwork

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .accessibilityHidden(true)
            Text("Reopen Ion")
                .font(Typeface.sans(30, .semibold, relativeTo: .largeTitle))
                .tracking(-0.5)
                .foregroundStyle(Theme.text)
            Text("To finish switching to \(next.name.lowercased()), \(Self.reopen)")
                .font(Typeface.sans(17))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if next.isMainnet {
                Text("Mainnet trades real money.")
                    .font(Typeface.sans(17, .medium))
                    .foregroundStyle(Theme.warning)
            }
            Text("Nothing is running now: trading is locked and no keys are in memory.")
                .font(Typeface.sans(15))
                .foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("reopenToSwitch")
    }

    #if os(macOS)
    private static let reopen = "quit Ion (Command-Q) and open it again."
    #else
    private static let reopen = "close Ion from the app switcher and open it again."
    #endif
}
