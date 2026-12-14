import Foundation
import Observation
import SwiftUI

/// The order ticket behind the phone's Trade tab and the Mac's order panel: what is typed, the
/// hidden stop sent with the order, the private switch, and the checks and calls behind Long and
/// Short. One copy, so both screens send exactly the same orders.
@MainActor @Observable
final class OrderTicket {
    /// What happened to the hidden stop sent with the last order.
    enum StopNote: Equatable {
        case working(String), done(String), failed(String)
    }

    static let fractions = [25, 50, 75, 100]

    var isLimit = false
    /// Open from the private balance, on a fresh address, instead of the vault account.
    var isPrivate = false
    var funding: Decimal = NetworkProfile.current.shield.sizes[0]
    var notionalText = "100"
    var limitText = ""
    var stopOn = false
    var stopText = ""
    var stopNote: StopNote?
    var pendingSide: Bool?
    /// Committed taps, for the press haptic.
    var taps = 0
    var approveError: String?
    var formError: String?

    private let model: AppModel
    private let shield: ShieldModel
    private let stops: StopsModel

    init(model: AppModel, shield: ShieldModel, stops: StopsModel) {
        self.model = model
        self.shield = shield
        self.stops = stops
    }

    // MARK: market

    var market: Market? { model.selectedMarket }
    var mid: Decimal? { model.mids[model.selectedCoin] }
    var szDecimals: Int { market?.szDecimals ?? 0 }
    var lev: LeverageSetting? { model.leverage[model.selectedCoin] }
    var notional: Decimal? { AddStopSheet.parse(notionalText) }
    var limitPrice: Decimal? { AddStopSheet.parse(limitText) }

    /// Your entry, your hidden stops and the stop on the order being set up, drawn on the chart.
    var chartLines: [ChartLine] {
        let coin = model.selectedCoin
        var lines: [ChartLine] = []
        if let position = model.shownPosition(coin) {
            lines.append(ChartLine(id: "entry", kind: .entry, price: position.entryPx, label: "Entry"))
        }
        for stop in stops.shownStops(for: .main, coin: coin, mids: model.mids) where stop.phase != .fired && stop.phase != .failed {
            lines.append(ChartLine(id: stop.id, kind: .hiddenStop, price: stop.trigger,
                                   label: stop.kind == .stopLoss ? "Hidden stop" : "Hidden take-profit"))
        }
        if stopOn, let trigger = AddStopSheet.parse(stopText), trigger > 0 {
            lines.append(ChartLine(id: "pending", kind: .pendingStop, price: trigger, label: "Stop on this order"))
        }
        return lines
    }

    /// What 100% buys: the vault's free margin times this coin's leverage, or the private funding.
    var buyingPower: Decimal? {
        if isPrivate { return funding }
        guard let free = model.shownAccount?.withdrawable else { return nil }
        return free * Decimal(lev?.value ?? 1)
    }

    func fractionValue(_ percent: Int) -> Decimal? {
        guard let base = buyingPower else { return nil }
        let value = HLWire.round(base * Decimal(percent) / 100, scale: 2, mode: .down)
        return value > 0 ? value : nil
    }

    /// The margin this order would take at the coin's leverage, for the facts row.
    var margin: String {
        notional.flatMap { n in lev.map { Fmt.usd(n / Decimal($0.value)) } } ?? Fmt.pending
    }

    /// Why the hidden stop cannot be used on this market, or nil.
    var stopUnavailable: String? {
        if !stops.isAvailable { return StopsModel.offMessage }
        if IonConfig.Stops.coinIndex[model.selectedCoin] == nil { return "Hidden stops cover BTC, ETH, SOL and HYPE for now." }
        return nil
    }

    static func fundingLabel(_ size: Decimal) -> String {
        "$" + size.formatted(.number.grouping(.automatic).locale(Fmt.display))
    }

    /// The mid on the venue's price grid, for the limit field's Mid button.
    func useMid() {
        if let mid { limitText = HLWire.string(HLWire.validPrice(mid, szDecimals: szDecimals, isBuy: true)) }
    }

    /// The coin changed: a limit or stop typed for the last one means nothing here.
    func coinChanged() {
        limitText = ""
        stopText = ""
        stopNote = nil
    }

    // MARK: sending

    /// Long or Short. `tappedAt` is the committed tap, where the latency clock starts.
    func send(isBuy: Bool, tappedAt: ContinuousClock.Instant) {
        if isLimit && limitPrice == nil {
            formError = "Enter a limit price, or tap Mid."
            return
        }
        let stop: PendingStop?
        switch checkedStop(isBuy: isBuy) {
        case .invalid: return
        case .off: stop = nil
        case .trigger(let trigger):
            // Named now: the note can land after you have moved to another coin.
            stop = PendingStop(trigger: trigger, name: "\(model.selectedCoin) hidden stop at \(Fmt.price(trigger, szDecimals: szDecimals))")
        }
        stopNote = nil
        if isPrivate {
            openPrivate(isBuy: isBuy, stop: stop)
            return
        }
        formError = nil
        taps += 1
        pendingSide = isBuy
        let (coin, amount, limit) = (model.selectedCoin, notional ?? 0, isLimit ? limitPrice : nil)
        Task {
            await model.placeOrder(isBuy: isBuy, notional: amount, limitPrice: limit, tappedAt: tappedAt, coin: coin)
            pendingSide = nil
            if let stop { await armAfterFill(stop, coin: coin, isBuy: isBuy) }
        }
    }

    func approve() async {
        approveError = await model.approveTrading()
    }

    private struct PendingStop {
        let trigger: Decimal
        /// "BTC hidden stop at 47,077", for the note under the receipt.
        let name: String
    }

    private enum StopCheck { case off, trigger(Decimal), invalid }

    /// The hidden stop's trigger, checked before the order goes out so a bad stop never leaves a
    /// position unguarded. `.invalid` puts the reason on screen.
    private func checkedStop(isBuy: Bool) -> StopCheck {
        guard stopOn else { return .off }
        if let stopUnavailable { formError = stopUnavailable; return .invalid }
        guard let trigger = AddStopSheet.parse(stopText), trigger > 0 else {
            formError = "Enter a hidden stop price, or turn it off."
            return .invalid
        }
        guard let reference = isLimit ? limitPrice : mid else {
            formError = "No \(model.selectedCoin) price yet. Wait a moment, then tap again."
            return .invalid
        }
        if isBuy && trigger >= reference {
            formError = "A long's stop goes below the price. Lower it, or tap Short."
            return .invalid
        }
        if !isBuy && trigger <= reference {
            formError = "A short's stop goes above the price. Raise it, or tap Long."
            return .invalid
        }
        return .trigger(trigger)
    }

    /// Funds a fresh address from the private balance, then opens there at market. The size check
    /// runs first so a too-small order never spends a funding round trip.
    private func openPrivate(isBuy: Bool, stop: PendingStop?) {
        guard let notional, notional >= HLWire.minimumNotional else {
            formError = HLWireError.belowMinimumNotional.errorDescription
            return
        }
        guard funding <= (shield.balance ?? 0) else {
            formError = "Your private balance is below \(Self.fundingLabel(funding)). Deposit \(ThisDevice.walletPlace)."
            return
        }
        formError = nil
        taps += 1
        pendingSide = isBuy
        let (coin, size, started) = (model.selectedCoin, funding, Date.now)
        Task {
            await shield.openPrivate(coin: coin, isBuy: isBuy, notional: notional, funding: size)
            pendingSide = nil
            if let stop { await armAfterPrivateOpen(stop, coin: coin, isBuy: isBuy, since: started) }
        }
    }

    /// After a vault fill: waits for the position on the account feed, then seals the stop over
    /// the whole position. A resting limit has nothing to guard yet.
    private func armAfterFill(_ stop: PendingStop, coin: String, isBuy: Bool) async {
        guard let receipt = model.lastReceipt, receipt.coin == coin, receipt.kind != .close else { return }
        switch receipt.outcome {
        case .success(.filled): break
        case .success(.resting):
            stopNote = .failed("The order is resting, so the \(stop.name) is not set. Add it from Positions once it fills.")
            return
        default:
            return // the receipt already says why
        }
        stopNote = .working("Sealing the \(stop.name)")
        var position: Position?
        for _ in 0..<40 {
            if let live = model.position(coin), live.isLong == isBuy { position = live; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let position else {
            // The fill can shrink or close a position on the other side: then there is nothing to guard.
            if let other = model.position(coin) {
                stopNote = .failed("That fill reduced your \(coin) \(other.isLong ? "long" : "short"), so the \(stop.name) is not set.")
            } else {
                stopNote = .failed("No open \(coin) position showed up, so the \(stop.name) is not set. Add it from Positions.")
            }
            return
        }
        await seal(stop, on: position, account: .main)
    }

    private func armAfterPrivateOpen(_ stop: PendingStop, coin: String, isBuy: Bool, since: Date) async {
        // A failed funding leaves no open position; the status line already says why.
        guard let item = shield.positions.first(where: { $0.coin == coin && $0.isLong == isBuy && $0.createdAt >= since && $0.stage == .open })
        else { return }
        stopNote = .working("Sealing the \(stop.name)")
        var position: Position?
        for _ in 0..<40 {
            if let live = shield.live[item.id], live.isLong == isBuy { position = live; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard let position else {
            stopNote = .failed("The private \(coin) position has not shown yet, so the \(stop.name) is not set. Add it from Positions.")
            return
        }
        await seal(stop, on: position, account: .shielded(item.id))
    }

    private func seal(_ stop: PendingStop, on position: Position, account: TradingAccount) async {
        if let error = await stops.add(position: position, account: account, kind: .stopLoss, trigger: stop.trigger, size: abs(position.size)) {
            stopNote = .failed("The \(stop.name) is not set: \(error)")
        } else {
            stopNote = .done("The \(stop.name) is set. Positions shows its state.")
        }
    }
}

/// The ticket's reactions to edits, applied by every screen that shows it: a new coin clears what
/// was typed for the old one, any edit clears the last refusal, a private order is always market,
/// and a market without hidden stops turns the stop off.
struct OrderTicketRules: ViewModifier {
    @Environment(AppModel.self) private var model
    let ticket: OrderTicket

    func body(content: Content) -> some View {
        content
            .onChange(of: model.selectedCoin) { ticket.coinChanged() }
            .onChange(of: ticket.formError) { _, error in
                // The refusal shows next to the buttons; say it to VoiceOver too.
                if let error { AccessibilityNotification.Announcement(error).post() }
            }
            .onChange(of: ticket.limitText) { ticket.formError = nil }
            .onChange(of: ticket.stopText) { ticket.formError = nil }
            .onChange(of: ticket.stopOn) { ticket.formError = nil }
            .onChange(of: ticket.isLimit) { ticket.formError = nil }
            .onChange(of: ticket.isPrivate) { if ticket.isPrivate { ticket.isLimit = false }; ticket.formError = nil }
            .onChange(of: ticket.stopUnavailable) { if ticket.stopUnavailable != nil { ticket.stopOn = false } }
    }
}
