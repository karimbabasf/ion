#if DEBUG
import AppKit
import OSLog

/// Screenshot runs (scripts/mac-shots.sh) open states per launch with `-ionShot <state,...>`, so
/// every screen is captured the same way each run without driving the window by hand. DEBUG only:
/// Release builds compile none of it. Pair with `-ionFixtures` for the funded-account samples.
enum ScreenshotRun {
    private static let log = Logger(subsystem: "com.karimbabasf.ion.mac", category: "shots")

    static var state: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-ionShot"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func apply(model: AppModel, window: WindowState, ticket: OrderTicket) async {
        guard let state else { return }
        // Markets, mids and the account arrive over the socket first (up to 10 s).
        for _ in 0..<40 where model.markets.isEmpty || model.mids.isEmpty {
            try? await Task.sleep(for: .milliseconds(250))
        }
        try? await Task.sleep(for: .seconds(1))
        // One window size for every shot, so runs compare.
        NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.setContentSize(NSSize(width: 1600, height: 940))
        window.showWallet = true
        for step in state.split(separator: ",") { await run(String(step), model: model, window: window, ticket: ticket) }
    }

    @MainActor
    private static func run(_ state: String, model: AppModel, window: WindowState, ticket: OrderTicket) async {
        switch state {
        case "create":
            guard model.phase == .onboarding else { log.notice("shots: a vault key already exists"); return }
            do {
                try await model.createWallet()
                log.notice("shots: vault key created, sealed to a Secure Enclave key (needs biometry: \(VaultKeyStore.needsBiometry))")
            } catch {
                log.error("shots: create failed: \(error.localizedDescription, privacy: .public)")
            }
        case "createpw":
            // The onboarding's "Use my login password instead", for a Mac whose Touch ID is off.
            guard model.phase == .onboarding else { log.notice("shots: a vault key already exists"); return }
            do {
                try await model.createWallet(passwordFallback: true)
                log.notice("shots: vault key created under the login password (needs biometry: \(VaultKeyStore.needsBiometry))")
            } catch {
                log.error("shots: create failed: \(error.localizedDescription, privacy: .public)")
            }
        case "reset":
            // Removes the keys a screenshot run made, so the first real launch makes its own.
            VaultKeyStore.deleteAll()
            FastKeyStore.deleteAll()
            log.notice("shots: test keys deleted")
        case "approve":
            log.notice("shots: approving the trading key, which reads the vault key")
            let result = await model.approveTrading()
            log.notice("shots: approve returned \(result ?? "nil", privacy: .public)")
        case "picker": window.showPicker = true
        case "nowallet": window.showWallet = false
        case "leverage": window.showLeverage = true
        case "stop": window.addingStop = model.selectedCoin
        case "orders": window.panel = .orders
        case "stops": window.panel = .stops
        case "backup": window.walletSheet = .backup
        case "levels": window.walletSheet = .leverage
        case "ticket":
            // A limit long with a hidden stop 2% under it: the chart draws the pending stop.
            guard let mid = ticket.mid else { return }
            ticket.isLimit = true
            ticket.limitText = HLWire.string(HLWire.validPrice(mid * Decimal(string: "0.995")!, szDecimals: ticket.szDecimals, isBuy: true))
            ticket.stopOn = true
            ticket.stopText = HLWire.string(HLWire.validPrice(mid * Decimal(string: "0.975")!, szDecimals: ticket.szDecimals, isBuy: false))
        case "refused":
            // A short with its stop on the wrong side: refused before anything is signed.
            ticket.stopOn = true
            ticket.stopText = ticket.mid.map { HLWire.string(HLWire.validPrice($0 * Decimal(string: "0.98")!, szDecimals: ticket.szDecimals, isBuy: false)) } ?? "1"
            // Let the ticket's edit reactions run first: they clear any earlier refusal.
            try? await Task.sleep(for: .milliseconds(300))
            ticket.send(isBuy: false, tappedAt: .now)
        default: break
        }
    }
}
#endif
