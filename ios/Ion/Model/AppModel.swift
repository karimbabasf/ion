import Foundation
import LocalAuthentication
import Observation
import OSLog

@MainActor
@Observable
final class AppModel {
    /// `switching`: the next launch opens on that network; this process has stopped.
    enum Phase: Equatable { case launching, onboarding, ready, switching(IonNetwork) }

    /// Fixed for the process (IonNetwork.current).
    let network = IonNetwork.current

    /// The bound on a market order: IOC limit at mid plus or minus this.
    static let slippage: Decimal = 0.01
    nonisolated static let agentName = "ion"
    /// Relock the fast key after this long in the background.
    static let sessionTimeout: Duration = .seconds(300)

    private(set) var phase: Phase = .launching
    private(set) var vaultAddress: String?
    private(set) var fastAddress: String?
    private(set) var agentApproved = false
    private(set) var markets: [Market] = []
    private(set) var mids: [String: Decimal] = [:]
    private(set) var prevDay: [String: Decimal] = [:]
    private(set) var account: AccountSummary?
    private(set) var positions: [Position] = []
    private(set) var openOrders: [OpenOrder] = []
    private(set) var leverage: [String: LeverageSetting] = [:]
    private(set) var assetContext: [String: AssetContext] = [:]
    /// When each coin's context last arrived, and when the last mids push arrived.
    private(set) var assetContextAt: [String: Date] = [:]
    private(set) var midsAt: Date?
    private(set) var connected = false
    private(set) var receipts: [OrderReceipt] = []
    private(set) var inFlight: Set<String> = []
    private(set) var tradingUnlocked = false
    var selectedCoin: String = IonStorage.current.string("selectedCoin") ?? "BTC" {
        didSet {
            IonStorage.current.set(selectedCoin, for: "selectedCoin")
            watchMarks([selectedCoin], as: "screen")
        }
    }
    /// A mark or mid older than this is not used for a stop decision (security review I6).
    nonisolated static let markMaxAge: TimeInterval = 10
    /// Coins whose marks stay live, by who needs them: "screen", "positions", "private", "stops".
    private var watched: [String: Set<String>] = [:]
    private var watchVersion = 0

    private var marketIndex: [String: Market] = [:]
    private let socket = HLSocket()
    private var fastKey: SecpKey?
    /// The evaluated Face ID or passcode of this trading session. Keychain items gated by user
    /// presence (the fast key, Shield secrets, private position keys) are read with it, once.
    private(set) var sessionContext: LAContext?
    /// Supplies private position keys; set by ShieldModel.
    weak var shield: ShieldModel?
    /// Set by StopsModel, so a network switch can stop it.
    weak var stops: StopsModel?
    /// After a network switch nothing more is sent from this process.
    private var stopped = false
    private var lastNonce: Int64 = 0
    private var backgroundedAt: ContinuousClock.Instant?
    let latencyLog = LatencyLog()

    var lastReceipt: OrderReceipt? { receipts.first }
    var selectedMarket: Market? { marketIndex[selectedCoin] }
    func market(_ coin: String) -> Market? { marketIndex[coin] }

    /// Hyperliquid's mark for `coin` if it arrived within `markMaxAge`, else nil.
    func freshMark(_ coin: String, now: Date = .now) -> Decimal? {
        Self.fresh(assetContext[coin]?.markPx, at: assetContextAt[coin], now: now)
    }

    /// The mid for `coin` if the last mids push arrived within `markMaxAge`, else nil.
    func freshMid(_ coin: String, now: Date = .now) -> Decimal? {
        Self.fresh(mids[coin], at: midsAt, now: now)
    }

    nonisolated static func fresh(_ value: Decimal?, at: Date?, now: Date, maxAge: TimeInterval = markMaxAge) -> Decimal? {
        guard let value, let at, now.timeIntervalSince(at) <= maxAge, at <= now.addingTimeInterval(1) else { return nil }
        return value
    }

    var watchedCoins: Set<String> { watched.values.reduce(into: Set<String>()) { $0.formUnion($1) } }

    /// Keeps the mark feed open for `coins` on behalf of `owner`; the socket follows the union.
    func watchMarks(_ coins: Set<String>, as owner: String) {
        guard watched[owner] != coins else { return }
        watched[owner] = coins
        watchVersion += 1
        let all = watchedCoins
        let version = watchVersion
        Task { await socket.setCoins(all, version: version) }
    }

    // MARK: lifecycle

    func launch() async {
        vaultAddress = VaultKeyStore.address
        fastAddress = FastKeyStore.address
        agentApproved = FastKeyStore.isApproved
        phase = vaultAddress == nil ? .onboarding : .ready
        watched["screen"] = [selectedCoin]
        await socket.start(user: vaultAddress, coin: selectedCoin) { [weak self] event in
            Task { @MainActor in self?.apply(event) }
        }
        await loadMarkets()
        if phase == .ready { await afterWalletReady() }
    }

    func sceneActive() {
        Task { await socket.ensureConnected() }
        if let backgroundedAt, backgroundedAt.duration(to: .now) > Self.sessionTimeout {
            fastKey = nil
            sessionContext?.invalidate()
            sessionContext = nil
            tradingUnlocked = false
        }
        backgroundedAt = nil
    }

    func sceneBackground() {
        backgroundedAt = .now
    }

    private func loadMarkets() async {
        do {
            let (list, prev) = try await HLHTTP.marketsAndPrevDay()
            markets = list
            marketIndex = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            prevDay = prev
            if marketIndex[selectedCoin] == nil { selectedCoin = "BTC" }
        } catch {
            hlLog.error("markets: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func afterWalletReady() async {
        guard let vault = vaultAddress else { return }
        async let agents = try? HLHTTP.approvedAgents(user: vault)
        async let lev = try? HLHTTP.leverage(user: vault, coin: selectedCoin)
        if let list = await agents, let fast = fastAddress {
            agentApproved = list.contains(fast)
            FastKeyStore.isApproved = agentApproved
        }
        if let setting = await lev { leverage[selectedCoin] = setting }
        #if DEBUG
        // Screenshot runs (scripts/mac-shots.sh) never answer the unlock prompt, so they skip it.
        if ProcessInfo.processInfo.arguments.contains("-ionNoUnlock") { return }
        #endif
        await unlockTrading()
    }

    private func apply(_ event: HLSocket.Event) {
        switch event {
        case .connected(let up): connected = up
        case .mids(let next):
            mids = next
            midsAt = .now
        case .account(let summary, let list):
            account = summary
            positions = list.sorted { abs($0.positionValue) > abs($1.positionValue) }
            watchMarks(Set(list.filter { $0.size != 0 }.map(\.coin)), as: "positions")
        case .openOrders(let list): openOrders = list
        case .assetContext(let coin, let ctx):
            assetContext[coin] = ctx
            assetContextAt[coin] = .now
            if let prev = ctx.prevDayPx { prevDay[coin] = prev }
        }
    }

    // MARK: wallet

    /// `passwordFallback`: Mac only, the person chose the login password because Touch ID is off.
    func createWallet(passwordFallback: Bool = false) async throws {
        let vault = try VaultKeyStore.create(passwordFallback: passwordFallback)
        fastKey = try FastKeyStore.createFresh()
        tradingUnlocked = true
        vaultAddress = vault
        fastAddress = fastKey?.address
        agentApproved = false
        phase = .ready
        await socket.setUser(vault)
        await refreshLeverage(coin: selectedCoin)
    }

    /// Face ID once per session; the fast key then stays in memory until the session times out.
    @discardableResult
    func unlockTrading() async -> Bool {
        if fastKey != nil { return true }
        do {
            let context = try await DeviceAuth.owner(reason: "Unlock trading")
            fastKey = try FastKeyStore.read(context: context)
            sessionContext = context
            tradingUnlocked = true
            return true
        } catch {
            hlLog.error("unlock: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Signs approveAgent with the vault key (Face ID) for the current fast key, or a fresh one if
    /// the current key was approved before. Returns an error message for the screen, or nil.
    func approveTrading() async -> String? {
        guard !inFlight.contains("approve") else { return nil }
        inFlight.insert("approve")
        defer { inFlight.remove("approve") }
        do {
            // The pending (never approved) key is reused; an approved key is only replaced by a
            // new one held in memory until the venue accepts it.
            let candidate: SecpKey
            let rotating: Bool
            if !FastKeyStore.isApproved, let current = fastKey {
                (candidate, rotating) = (current, false)
            } else if !FastKeyStore.isApproved, FastKeyStore.address != nil {
                (candidate, rotating) = (try await FastKeyStore.unlock(reason: "Unlock trading"), false)
            } else {
                (candidate, rotating) = (try SecpKey.generate(), true)
            }
            let agent = candidate.address
            let nonce = nextNonce()
            let signature = try await VaultKeyStore.withVaultKey(reason: "Approve this \(ThisDevice.name)'s trading key") { vault in
                try HLSigner.signApproveAgent(agentAddress: agent, agentName: Self.agentName, nonce: nonce, vaultKey: vault)
            }
            let action = HLActions.approveAgent(agentAddress: agent, agentName: Self.agentName, nonce: nonce)
            let sentAt = ContinuousClock.now
            let outcome: ExchangeOutcome
            do {
                outcome = try await send(HLActions.exchangePayload(action: action, nonce: nonce, signature: signature))
            } catch {
                logApprove(.failure(receiptError(error)), sentAt: sentAt)
                throw error
            }
            logApprove(.success(outcome), sentAt: sentAt)
            if case .rejected(let message) = outcome {
                return Self.approveRejection(message, vault: vaultAddress, network: network)
            }
            if rotating {
                do { try FastKeyStore.store(candidate) } catch {
                    // The venue now trusts a key this phone failed to keep: approving again fixes it.
                    return "Approved, but the new key could not be saved. Approve again."
                }
            }
            fastKey = candidate
            fastAddress = agent
            tradingUnlocked = true
            agentApproved = true
            FastKeyStore.isApproved = true
            return nil
        } catch DeviceAuthError.cancelled {
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: trading

    /// Opens or adds to a position. `limitPrice` nil means market (IOC at mid plus or minus 1%).
    func placeOrder(isBuy: Bool, notional: Decimal, limitPrice: Decimal?, tappedAt: ContinuousClock.Instant,
                    coin requestedCoin: String? = nil, account: TradingAccount = .main) async {
        let coin = requestedCoin ?? selectedCoin
        let kind: OrderReceipt.Kind = limitPrice == nil ? .market : .limit
        do {
            guard let market = marketIndex[coin], let mid = mids[coin] else {
                throw ReceiptError(message: "No price for \(coin) yet.", ambiguous: false)
            }
            guard notional >= HLWire.minimumNotional else { throw ReceiptError(message: HLWireError.belowMinimumNotional.errorDescription!, ambiguous: false) }
            let price: Decimal
            if let limitPrice {
                price = HLWire.validPrice(limitPrice, szDecimals: market.szDecimals, isBuy: isBuy)
            } else {
                price = HLWire.marketLimit(mid: mid, isBuy: isBuy, slippage: Self.slippage, szDecimals: market.szDecimals)
            }
            let size = try HLWire.floorSize(notional / price, szDecimals: market.szDecimals)
            let order = HLActions.Order(asset: market.index, isBuy: isBuy, price: price, size: size,
                                        reduceOnly: false, tif: limitPrice == nil ? .ioc : .gtc)
            await submit(HLActions.order([order]), kind: kind, coin: coin, isBuy: isBuy, tappedAt: tappedAt, account: account)
        } catch {
            record(kind: kind, coin: coin, isBuy: isBuy, outcome: .failure(receiptError(error)), tappedAt: tappedAt, account: account)
        }
    }

    /// Closes the whole position with a reduce-only IOC at mid plus or minus 1%.
    func close(_ position: Position, tappedAt: ContinuousClock.Instant, account: TradingAccount = .main) async {
        let isBuy = !position.isLong
        do {
            guard let market = marketIndex[position.coin], let mid = mids[position.coin] else {
                throw ReceiptError(message: "No price for \(position.coin) yet.", ambiguous: false)
            }
            let price = HLWire.marketLimit(mid: mid, isBuy: isBuy, slippage: Self.slippage, szDecimals: market.szDecimals)
            let order = HLActions.Order(asset: market.index, isBuy: isBuy, price: price, size: abs(position.size),
                                        reduceOnly: true, tif: .ioc)
            await submit(HLActions.order([order]), kind: .close, coin: position.coin, isBuy: isBuy, tappedAt: tappedAt,
                         key: Self.closeKey(position.coin, account), account: account)
        } catch {
            record(kind: .close, coin: position.coin, isBuy: isBuy, outcome: .failure(receiptError(error)), tappedAt: tappedAt, account: account)
        }
    }

    func cancel(_ order: OpenOrder) async {
        guard let market = marketIndex[order.coin] else { return }
        await submit(HLActions.cancel(asset: market.index, oid: order.oid), kind: .cancel, coin: order.coin,
                     isBuy: order.isBuy, tappedAt: .now, key: "cancel:\(order.oid)")
    }

    /// Sets leverage for a coin ahead of time, so a trade never waits on it. Returns an error
    /// message or nil.
    func setLeverage(coin: String, value: Int, isCross: Bool) async -> String? {
        guard let market = marketIndex[coin] else { return "Unknown market." }
        let receipt = await submit(HLActions.updateLeverage(asset: market.index, isCross: isCross, leverage: value),
                                   kind: .leverage, coin: coin, isBuy: true, tappedAt: .now, key: "leverage:\(coin)", log: false)
        switch receipt?.outcome {
        case .success(.rejected(let message)): return friendly(message)
        case .failure(let error): return error.message
        case .success: leverage[coin] = LeverageSetting(value: value, isCross: isCross); return nil
        case nil: return nil
        }
    }

    static func closeKey(_ coin: String, _ account: TradingAccount) -> String { "close:\(account.tag):\(coin)" }

    /// The open position in a coin, if any.
    func position(_ coin: String) -> Position? { positions.first { $0.coin == coin } }

    func refreshLeverage(coin: String) async {
        guard let vault = vaultAddress, let setting = try? await HLHTTP.leverage(user: vault, coin: coin) else { return }
        leverage[coin] = setting
    }

    /// Signs with the fast key and posts. The hot path: everything here runs between a tap and the
    /// venue's answer.
    @discardableResult
    private func submit(_ action: MsgValue, kind: OrderReceipt.Kind, coin: String, isBuy: Bool,
                        tappedAt: ContinuousClock.Instant, key: String = "order", log: Bool = true,
                        account: TradingAccount = .main) async -> OrderReceipt? {
        guard !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        do {
            let signer = try await signingKey(for: account)
            let nonce = nextNonce()
            let signature = try HLSigner.signL1(action, nonce: nonce, key: signer)
            let outcome = try await send(HLActions.exchangePayload(action: action, nonce: nonce, signature: signature))
            return record(kind: kind, coin: coin, isBuy: isBuy, outcome: .success(outcome), tappedAt: tappedAt, log: log, account: account)
        } catch {
            return record(kind: kind, coin: coin, isBuy: isBuy, outcome: .failure(receiptError(error)), tappedAt: tappedAt, log: log, account: account)
        }
    }

    /// The key that signs L1 actions for an account: the fast key (an agent) for the vault account,
    /// the position's own key for a private position.
    func signingKey(for account: TradingAccount) async throws -> SecpKey {
        switch account {
        case .main:
            guard await unlockTrading(), let fastKey else {
                throw ReceiptError(message: "Trading is locked. Unlock with \(ThisDevice.biometry).", ambiguous: false)
            }
            return fastKey
        case .shielded(let address):
            guard await unlockTrading(), let key = try shield?.positionKey(address) else {
                throw ReceiptError(message: "This private position's key is missing.", ambiguous: false)
            }
            return key
        }
    }

    /// Signs an L1 action with `key` and posts it, outside the receipts (stops and Shield use this).
    func postL1(_ action: MsgValue, key: SecpKey) async throws -> ExchangeOutcome {
        let nonce = nextNonce()
        return try await send(HLActions.exchangePayload(action: action, nonce: nonce, signature: try HLSigner.signL1(action, nonce: nonce, key: key)))
    }

    /// Posts a user-signed action (approveAgent, usdSend) whose signature the caller made.
    func postSigned(_ action: MsgValue, nonce: Int64, signature: EVMSignature) async throws -> ExchangeOutcome {
        try await send(HLActions.exchangePayload(action: action, nonce: nonce, signature: signature))
    }

    /// WebSocket first; HTTPS only when the socket is down or the frame failed to go out, both of
    /// which mean nothing reached the venue, so the fallback cannot double an order.
    private func send(_ payload: MsgValue) async throws -> ExchangeOutcome {
        guard !stopped else { throw ReceiptError(message: "Ion is switching networks. Reopen Ion.", ambiguous: false) }
        do {
            return try await socket.post(payload)
        } catch HLClientError.notConnected, HLClientError.sendFailed {
            return try await HLHTTP.exchange(payload)
        }
    }

    /// latency.csv is backed up and tags rows with the vault's fast key, so only the vault account's
    /// actions go in: a private position's row there, failed or not, would link the vault to that
    /// address (security review L7).
    @discardableResult
    private func record(kind: OrderReceipt.Kind, coin: String, isBuy: Bool, outcome: Result<ExchangeOutcome, ReceiptError>,
                        tappedAt: ContinuousClock.Instant, log: Bool = true, account: TradingAccount = .main) -> OrderReceipt {
        let receipt = OrderReceipt(kind: kind, coin: coin, isBuy: isBuy, outcome: outcome, latencyMs: Self.ms(since: tappedAt), at: .now)
        receipts.insert(receipt, at: 0)
        if receipts.count > 50 { receipts.removeLast() }
        if log, account == .main, kind != .cancel { latencyLog.append(receipt, signer: fastAddress) }
        return receipt
    }

    /// approveAgent goes in latency.csv too, signed by the vault key; `ms` is the send to the
    /// venue's answer (Face ID time left out).
    private func logApprove(_ outcome: Result<ExchangeOutcome, ReceiptError>, sentAt: ContinuousClock.Instant) {
        latencyLog.appendRow(at: .now, kind: "Approve", coin: "", side: "", ms: Self.ms(since: sentAt),
                             signer: vaultAddress, outcome: LatencyLog.text(outcome))
    }

    private static func ms(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    private func receiptError(_ error: Error) -> ReceiptError {
        if let e = error as? ReceiptError { return e }
        if let e = error as? HLClientError { return ReceiptError(message: e.errorDescription ?? "Network error.", ambiguous: e.isAmbiguous) }
        if let e = error as? LocalizedError, let text = e.errorDescription { return ReceiptError(message: text, ambiguous: false) }
        return ReceiptError(message: error.localizedDescription, ambiguous: false)
    }

    /// The venue's words, turned into what they mean for this person.
    func friendly(_ message: String) -> String {
        Self.friendly(message, fast: fastAddress, vault: vaultAddress, network: network)
    }

    /// An address in a venue answer is the signer or user the venue recovered from the signature,
    /// so a rejection turns into advice only when it names this phone's own key; anything else is
    /// shown as the venue wrote it.
    nonisolated static func friendly(_ message: String, fast: String?, vault: String?, network: IonNetwork) -> String {
        if let fast, message.contains("does not exist"), names(message, fast) {
            return "Rejected. Approve your trading key \(ThisDevice.walletPlace) first."
        }
        if message.hasPrefix("Must deposit"), let vault, names(message, vault) {
            return network.isMainnet ? "Rejected. Deposit USDC to this wallet first." : "Rejected. Send testnet USDC to this wallet first."
        }
        if message.contains("Insufficient margin") { return "Rejected. Not enough margin: add funds or lower the size." }
        return message
    }

    /// approveAgent's answer for the screen. "Must deposit ... User: 0x..." becomes the funding step
    /// only when the user it names is this vault: that address is the signer the venue recovered,
    /// so the match also proves the vault signed for this network.
    nonisolated static func approveRejection(_ message: String, vault: String?, network: IonNetwork) -> String {
        guard message.hasPrefix("Must deposit"), let vault, names(message, vault) else { return message }
        return network.isMainnet ? "Deposit USDC to this wallet first, then approve." : "Fund this wallet with testnet USDC first, then approve."
    }

    /// True when `message` carries `address` as a whole word (an exact 0x address, any case).
    nonisolated static func names(_ message: String, _ address: String) -> Bool {
        let want = address.lowercased()
        return message.lowercased().split(whereSeparator: { !($0.isHexDigit || $0 == "x") }).contains { $0 == want }
    }

    // MARK: network

    /// Nothing is running that a switch would cut off: no order, approval, stop or Shield action.
    var canSwitchNetwork: Bool {
        inFlight.isEmpty && shield?.progress == nil && (stops?.inFlight.isEmpty ?? true)
    }

    /// Saves `next` for the next launch, then stops everything this process runs for its network:
    /// the socket, Shield and stop work, and every key and session in memory. Ion never exits on
    /// its own; the person reopens it, and one process never runs two networks.
    func switchNetwork(to next: IonNetwork) async {
        guard next != network, canSwitchNetwork, !stopped else { return }
        IonNetwork.choose(next)
        stopped = true
        phase = .switching(next)
        fastKey = nil
        sessionContext?.invalidate()
        sessionContext = nil
        tradingUnlocked = false
        shield?.shutDown()
        stops?.shutDown()
        await socket.stop()
    }

    /// Unix milliseconds, strictly increasing: the venue keeps the 100 highest nonces per signer
    /// and refuses repeats.
    func nextNonce() -> Int64 {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        lastNonce = max(now, lastNonce + 1)
        return lastNonce
    }
}

/// Tap-to-answer times, one CSV line per action, in the app's Documents folder (latency.csv on
/// testnet, mainnet.latency.csv on mainnet). `signer` is the key that signed: the fast key for
/// orders, the vault key for approveAgent.
struct LatencyLog {
    let url = IonStorage.current.documentsFile("latency.csv")

    func append(_ receipt: OrderReceipt, signer: String?) {
        appendRow(at: receipt.at, kind: receipt.kind.rawValue, coin: receipt.coin, side: receipt.isBuy ? "buy" : "sell",
                  ms: receipt.latencyMs, signer: signer, outcome: Self.text(receipt.outcome))
    }

    static func text(_ outcome: Result<ExchangeOutcome, ReceiptError>) -> String {
        switch outcome {
        case .success(.filled(let size, let px, _)): "filled \(size)@\(px)"
        case .success(.resting(let oid)): "resting \(oid)"
        case .success(.accepted): "accepted"
        case .success(.rejected(let message)): "rejected: \(message)"
        case .failure(let error): "error: \(error.message)"
        }
    }

    func appendRow(at: Date, kind: String, coin: String, side: String, ms: Int, signer: String?, outcome: String) {
        let line = [
            ISO8601DateFormatter().string(from: at), kind, coin, side, String(ms), signer ?? "",
            "\"" + outcome.replacingOccurrences(of: "\"", with: "'") + "\"",
        ].joined(separator: ",") + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(("time,kind,coin,side,ms,signer,outcome\n" + line).utf8).write(to: url)
        }
    }
}

/// A Hyperliquid account this phone trades: the vault account, or a private position's fresh
/// address (Ion Shield), named by that address.
enum TradingAccount: Hashable, Sendable {
    case main
    case shielded(String)

    var tag: String {
        switch self {
        case .main: "main"
        case .shielded(let address): address
        }
    }
}
