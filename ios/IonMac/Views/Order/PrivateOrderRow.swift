import SwiftUI

/// The private switch and, when on, the funding size. Sizes above the private balance are off.
struct PrivateOrderRow: View {
    @Environment(ShieldModel.self) private var shield
    @Environment(OrderTicket.self) private var ticket
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Bindable(ticket).isPrivate) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Private").font(Typeface.sans(15, .medium)).foregroundStyle(Theme.text)
                    Text(!shield.isAvailable ? "Not live on mainnet yet"
                         : shield.isSetUp ? "From your private balance, on a fresh address" : "Set up a private balance in Wallet first")
                        .font(Typeface.sans(13))
                        .foregroundStyle(Theme.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tint(Theme.accent)
            .disabled(!shield.isSetUp)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("privateSwitch")

            if ticket.isPrivate {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Funding for the fresh address")
                        .font(Typeface.sans(13))
                        .foregroundStyle(Theme.tertiary)
                        .padding(.horizontal, 4)
                    HStack(spacing: 6) {
                        ForEach(NetworkProfile.current.shield.sizes, id: \.self) { size in
                            let selected = ticket.funding == size
                            Button { ticket.funding = size } label: {
                                Text(OrderTicket.fundingLabel(size)).font(Typeface.mono(14, .medium))
                            }
                            .buttonStyle(FillButtonStyle(fill: selected ? Theme.raised : Theme.well,
                                                         label: selected ? Theme.text : Theme.secondary, height: 44, radius: 12))
                            .disabled(size > (shield.balance ?? 0))
                            .accessibilityLabel("Fund with \(OrderTicket.fundingLabel(size))")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("funding\(HLWire.string(size))")
                        }
                    }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}
