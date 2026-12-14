import SwiftUI

struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var creating = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.network.isMainnet ? "MAINNET, real money" : "TESTNET")
                .font(Typeface.mono(12, .medium))
                .tracking(1.5)
                .foregroundStyle(Theme.warning)
                .padding(.top, 24)
                .accessibilityIdentifier("networkLabel")

            Spacer()

            Text("Ion")
                .font(Typeface.sans(64, .semibold, relativeTo: .largeTitle))
                .tracking(-2)
                .foregroundStyle(Theme.text)
            Text("Fast perps on Hyperliquid.\nYour key never leaves this \(ThisDevice.name).")
                .font(Typeface.sans(20, .regular, relativeTo: .title3))
                .foregroundStyle(Theme.secondary)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 14) {
                fact("lock.shield", "Vault key", "Made here, sealed by the Secure Enclave. \(ThisDevice.biometry) on every use.")
                fact("bolt", "Trading key", "Approved once by the vault. Trades in one \(ThisDevice.tap), cannot withdraw.")
                if model.network.isMainnet {
                    fact("exclamationmark.triangle", "Real money", "Orders trade real USDC on Hyperliquid. There is no backup yet: if this \(ThisDevice.name) is lost or \(ThisDevice.biometry) is reset, the funds on this wallet are gone.")
                } else {
                    fact("testtube.2", "Testnet only", "No real money until the security review.")
                }
            }
            .padding(.top, 40)

            Spacer()

            if let error {
                Text(error)
                    .font(Typeface.sans(15))
                    .foregroundStyle(Theme.error)
                    .padding(.bottom, 12)
            }

            Button {
                Task { await create() }
            } label: {
                BusyLabel(text: "Create wallet", busy: creating, tint: Theme.accent)
            }
            .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 60, radius: 20))
            .disabled(creating)
            .accessibilityIdentifier("createWallet")
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 24)
    }

    private func fact(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Typeface.sans(16, .medium)).foregroundStyle(Theme.text)
                Text(detail).font(Typeface.sans(15)).foregroundStyle(Theme.secondary)
            }
        }
    }

    private func create() async {
        creating = true
        defer { creating = false }
        do {
            try await model.createWallet()
        } catch {
            self.error = "Couldn't create your wallet. Check that \(ThisDevice.biometry) and a \(ThisDevice.secret) are set up, then try again. (\(error.localizedDescription))"
        }
    }
}
