import SwiftUI

/// Stub for G1. The passkey-encrypted iCloud backup of the vault key lands in a later gate; the
/// architecture requires it before the first real deposit.
struct BackupView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "icloud")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .padding(.top, 24)
                .accessibilityHidden(true)
            Text("Backup is not built yet")
                .font(Typeface.sans(26, .semibold, relativeTo: .title))
                .foregroundStyle(Theme.text)
            Text("A later build encrypts your vault key with a passkey and keeps it in iCloud, so a new \(ThisDevice.name) can restore it.")
                .font(Typeface.sans(16))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.network.isMainnet
                 ? "Until then the vault key exists only on this \(ThisDevice.name). Erasing the \(ThisDevice.name) or re-enrolling \(ThisDevice.biometry) destroys it, and with it every dollar on this wallet. This is mainnet: real money is at risk without a backup."
                 : "Until then the vault key exists only on this \(ThisDevice.name). Erasing the \(ThisDevice.name) or re-enrolling \(ThisDevice.biometry) destroys it. This is testnet, so no real money is at risk.")
                .font(Typeface.sans(16))
                .foregroundStyle(Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Set up backup") {}
                .buttonStyle(FillButtonStyle(fill: Theme.accentFill, label: Theme.accent, height: 56, radius: 18))
                .disabled(true)
                .accessibilityHint("Not available in this build")
            Text("Not available in this build.")
                .font(Typeface.sans(13))
                .foregroundStyle(Theme.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 16)
        }
        .padding(.horizontal, 20)
        .background(Theme.ground)
        .navigationTitle("Backup")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .toolbar(.visible, for: .navigationBar)
        #endif
    }
}
