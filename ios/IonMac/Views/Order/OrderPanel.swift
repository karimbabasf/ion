import SwiftUI

/// The order ticket in the right column, top to bottom in the order a trader fills it: type and
/// leverage, size, the hidden stop, then Long and Short pinned at the bottom with the venue's
/// answer above them. The ticket itself (checks, sending, arming the stop) is shared with the phone.
struct OrderPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(ShieldModel.self) private var shield
    @Environment(OrderTicket.self) private var ticket
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !model.agentApproved && !ticket.isPrivate { ApprovalNotice() }
                    HStack(spacing: 6) {
                        segmented
                        LeverageChip()
                    }
                    if ticket.isLimit { limitRow }
                    sizeField
                    fractionChips
                    facts
                    OrderStopRow(isOn: Bindable(ticket).stopOn, priceText: Bindable(ticket).stopText, focused: $focused,
                                 reference: ticket.isLimit ? ticket.limitPrice : ticket.mid, unavailable: ticket.stopUnavailable)
                    PrivateOrderRow()
                }
                .padding(12)
            }
            .scrollBounceBehavior(.basedOnSize)
            OrderActions(focused: $focused)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .panel()
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: ticket.isLimit)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: ticket.isPrivate)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: ticket.stopOn)
    }

    private var segmented: some View {
        HStack(spacing: 4) {
            SegmentButton(title: "Market", selected: !ticket.isLimit) { ticket.isLimit = false }
                .accessibilityIdentifier("market")
            SegmentButton(title: "Limit", selected: ticket.isLimit, enabled: !ticket.isPrivate) { ticket.isLimit = true }
                .accessibilityIdentifier("limit")
        }
        .padding(3)
        .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
    }

    private var limitRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Limit price").font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            HStack(spacing: 6) {
                TextField("0", text: Bindable(ticket).limitText)
                    .font(Typeface.mono(18, .medium))
                    .foregroundStyle(Theme.text)
                    .focused($focused)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
                    .accessibilityLabel("Limit price")
                    .accessibilityIdentifier("limitPrice")
                Button("Mid") { ticket.useMid() }
                    .buttonStyle(FillButtonStyle(fill: Theme.raised, label: Theme.text, height: 52, radius: 16))
                    .frame(width: 56)
                    .help("Use the mid price")
            }
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }

    private var sizeField: some View {
        let px = ticket.isLimit ? ticket.limitPrice : ticket.mid
        return VStack(alignment: .leading, spacing: 4) {
            Text("Size").font(Typeface.sans(13)).foregroundStyle(Theme.tertiary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("$").font(Typeface.mono(20, .medium)).foregroundStyle(Theme.tertiary)
                TextField("0", text: Bindable(ticket).notionalText)
                    .textFieldStyle(.plain)
                    .font(Typeface.mono(20, .medium))
                    .foregroundStyle(Theme.text)
                    .focused($focused)
                    .accessibilityLabel("Order size in dollars")
                    .accessibilityIdentifier("notional")
                if let notional = ticket.notional, let px, px > 0 {
                    Text("≈ \(Fmt.size(notional / px, szDecimals: ticket.szDecimals)) \(model.selectedCoin)")
                        .font(Typeface.mono(13))
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Theme.well, in: .rect(cornerRadius: Theme.controlRadius, style: .continuous))
        }
    }

    private var fractionChips: some View {
        HStack(spacing: 6) {
            ForEach(OrderTicket.fractions, id: \.self) { percent in
                let value = ticket.fractionValue(percent)
                let selected = value != nil && ticket.notional == value
                Button {
                    if let value { ticket.notionalText = HLWire.string(value); focused = false }
                } label: {
                    Text("\(percent)%").font(Typeface.mono(14, .medium))
                }
                .buttonStyle(FillButtonStyle(fill: selected ? Theme.raised : Theme.well,
                                             label: selected ? Theme.text : Theme.secondary, height: 44, radius: 12,
                                             disabledFill: Theme.well))
                .disabled(value == nil)
                .help(value == nil ? "Nothing to size from yet" : "\(percent)% of \(ticket.isPrivate ? "the funding" : "buying power")")
                .accessibilityLabel("\(percent) percent of \(ticket.isPrivate ? "the funding" : "buying power")")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("fraction\(percent)")
            }
        }
    }

    private var facts: some View {
        VStack(spacing: 4) {
            if ticket.isPrivate {
                fact("Funding", OrderTicket.fundingLabel(ticket.funding))
                fact("Private balance", Fmt.usd(shield.balance))
            } else {
                fact("Available", Fmt.usd(model.shownAccount?.withdrawable ?? (model.connected ? 0 : nil)))
                fact("Margin", ticket.margin)
                fact("Buying power", Fmt.usd(ticket.buyingPower))
            }
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(Typeface.sans(14)).foregroundStyle(Theme.tertiary)
            Spacer()
            Text(value).font(Typeface.mono(14, .medium)).foregroundStyle(Theme.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}
