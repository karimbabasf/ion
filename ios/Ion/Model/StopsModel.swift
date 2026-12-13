import Foundation
import Observation
import OSLog

/// A stop or take-profit Hyperliquid never sees until it fires. The phone keeps the plaintext (and
/// the cancel key) in the Keychain; the chain and the relayer hold only ciphertexts.
struct HiddenStop: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case stopLoss, takeProfit }
    enum Phase: String, Codable, Sendable { case sealing, live, unsealed, fired, failed }

    /// 16 random bytes, hex: the stop's account seed on Solana.
    let id: String
    /// `TradingAccount.tag` of the position it protects.
    let account: String
    let coin: String
    let positionIsLong: Bool
    let kind: Kind
    let trigger: Decimal
    let size: Decimal
    let cancelKey: String
    var phase: Phase
    var note: String?
    var disasterOid: Int64?
    let createdAt: Date

    var tradingAccount: TradingAccount { account == "main" ? .main : .shielded(account) }
    /// Fires when the mark is at or above the trigger (a long's take-profit, a short's stop).
    var above: Bool { positionIsLong == (kind == .takeProfit) }
}

@MainActor
@Observable
final class StopsModel {
    enum Display: Equatable { case sealing, watched, backstopOnly, fired, failed(String) }

    private static let listAccount = "stops.list"
    /// The relayer switches the backstop on after 12 s without a heartbeat; the phone uses the same.
    static let heartbeatTimeout: TimeInterval = 12
    nonisolated static let watchAgentName = "ion-watch"

    private unowned let app: AppModel
    private unowned let shield: ShieldModel
    private(set) var stops: [HiddenStop] = []
    private(set) var armed: Set<String> = []
    private(set) var lastHeartbeat: Date?
    private(set) var backstopOn = false
    private(set) var inFlight: Set<String> = []
    private(set) var lastError: String?
    /// Distance of the public disaster stop from the mark, as a fraction.
    var disasterDistance: Decimal = Decimal(string: UserDefaults.standard.string(forKey: "disasterDistance") ?? "") ?? 0.03 {
        didSet { UserDefaults.standard.set(HLWire.string(disasterDistance), forKey: "disasterDistance") }
    }
    private var eventsTask: Task<Void, Never>?
    private var attested: (key: Data, epoch: UInt32, at: Date)?
    private var heartbeatKey: String?
    private var verifying = false
    /// Stops with a backstop close running: one close per stop, however many events arrive.
    private var firing: Set<String> = []

    init(app: AppModel, shield: ShieldModel) {
        self.app = app
        self.shield = shield
    }

    private static let mxe = try! Data(hex: IonConfig.Stops.mxeX25519)

    func load() {
        try? readList()
        eventsTask?.cancel()
        eventsTask = Task { [weak self] in
            for await event in RelayerAPI.events() { self?.apply(event) }
        }
    }

    /// The list holds every live stop's cancel key, so a read that failed (Face ID cancelled at
    /// launch) must never let a later save overwrite it: saves wait until a read succeeds.
    private var listRead = false

    private func readList() throws {
        guard !listRead else { return }
        if let raw = try SecretStore.get(Self.listAccount, context: app.sessionContext) {
            stops = try JSONDecoder().decode([HiddenStop].self, from: raw)
        }
        listRead = true
    }

    private func save() {
        guard listRead else { return }
        try? SecretStore.set(try JSONEncoder().encode(stops), account: Self.listAccount)
    }

    func stops(for account: TradingAccount, coin: String) -> [HiddenStop] {
        stops.filter { $0.account == account.tag && $0.coin == coin }
    }

    func display(_ stop: HiddenStop) -> Display {
        switch stop.phase {
        case .sealing: return .sealing
        case .fired: return .fired
        case .failed: return .failed(stop.note ?? "Not sent. Clear it and add the stop again.")
        case .unsealed: return .backstopOnly
        case .live:
            let fresh = lastHeartbeat.map { Date().timeIntervalSince($0) < Self.heartbeatTimeout } ?? false
            // "Watched" only for a watcher key this phone attested itself, not the relayer's word.
            let verified = heartbeatKey != nil && heartbeatKey == attested?.key.hexString
            return fresh && !backstopOn && verified && armed.contains(stop.id) ? .watched : (fresh && !backstopOn ? .sealing : .backstopOnly)
        }
    }

    // MARK: events

    private func apply(_ event: RelayerAPI.Event) {
        switch event {
        case .heartbeat(let ids, let watcherKey):
            armed = ids
            lastHeartbeat = .now
            heartbeatKey = watcherKey
            if let watcherKey, watcherKey != attested?.key.hexString, !verifying {
                verifying = true
                Task { _ = try? await verifiedWatcher(); verifying = false }
            }
        case .fired(let id, let ok):
            if ok {
                update(id) { $0.phase = .fired; $0.note = "Fired by the enclave" }
            } else if let stop = stops.first(where: { $0.id == id && $0.phase == .live }) {
                // Hyperliquid refused the watcher's order: the phone closes with its own key.
                Task { await fireBackstop(stop) }
            }
        case .backstop(let on):
            backstopOn = on
        case .backstopFired(let ids):
            for id in ids { if let stop = stops.first(where: { $0.id == id && $0.phase == .live }) { Task { await fireBackstop(stop) } } }
        case .connected:
            // The event stream has no replay (relayer/API.md): a fire sent while the app was away is read from the chain.
            Task { await reconcile() }
        case .retired:
            break
        }
    }

    /// Fires every live stop the chain shows as fired, for events missed while disconnected.
    private func reconcile() async {
        for stop in stops where stop.phase == .live {
            if (try? await chainStatus(stop.id)) == .some(IonConfig.Stops.statusFired) { await fireBackstop(stop) }
        }
    }

    /// The backstop found the stop crossed while the watcher was down, or Hyperliquid refused the
    /// watcher's order: the phone closes with the account's own trading key, then retires the stop.
    /// The relayer's word alone never closes a position: the chain must show the stop fired, or
    /// Hyperliquid's own mark must be past the trigger.
    private func fireBackstop(_ stop: HiddenStop) async {
        guard !firing.contains(stop.id) else { return }
        firing.insert(stop.id)
        defer { firing.remove(stop.id) }
        var mid = app.mids[stop.coin]
        for _ in 0..<10 where mid == nil {
            try? await Task.sleep(for: .seconds(1))
            mid = app.mids[stop.coin]
        }
        guard let market = app.market(stop.coin), let mid else {
            update(stop.id) { $0.note = "This stop was reported as hit, but there is no \(stop.coin) price yet. Check the position." }
            return
        }
        let chainFired = (try? await chainStatus(stop.id)) == .some(IonConfig.Stops.statusFired)
        guard chainFired || Self.crossed(stop, mark: app.assetContext[stop.coin]?.markPx ?? mid) else {
            update(stop.id) { $0.note = "The relayer reported this stop as hit, but the price has not reached it. It stays in place." }
            return
        }
        guard stops.first(where: { $0.id == stop.id })?.phase == .live else { return }
        let isBuy = !stop.positionIsLong
        do {
            guard let user = stop.tradingAccount == .main ? app.vaultAddress : stop.account,
                  let state = try await HLHTTP.clearinghouse(user: user) else { throw APIError(message: "Hyperliquid did not answer.") }
            guard let open = state.1.first(where: { $0.coin == stop.coin && $0.size != 0 }), open.isLong == stop.positionIsLong else {
                update(stop.id) { $0.phase = .fired; $0.note = "Fired; the position was already closed" }
                try? await RelayerAPI.retire(id: try Data(hex: stop.id))
                return
            }
            let size = min(stop.size, abs(open.size))
            let key = try await app.signingKey(for: stop.tradingAccount)
            let price = HLWire.marketLimit(mid: mid, isBuy: isBuy, slippage: 0.05, szDecimals: market.szDecimals)
            let order = HLActions.Order(asset: market.index, isBuy: isBuy, price: price, size: size, reduceOnly: true, tif: .ioc)
            let outcome = try await app.postL1(HLActions.order([order]), key: key)
            // Fired only once Hyperliquid filled the whole size; otherwise the stop stays and says why.
            guard case .filled(let filledText, _, _) = outcome, let filled = Decimal(string: filledText), filled >= size else {
                let why: String
                switch outcome {
                case .rejected(let text): why = app.friendly(text)
                case .filled(let filledText, _, _): why = "only \(filledText) \(stop.coin) filled."
                default: why = "the order did not fill."
                }
                update(stop.id) { $0.note = "The stop was hit but the close did not complete: \(why) Close it from Positions." }
                return
            }
            update(stop.id) { $0.phase = .fired; $0.note = "Fired by the backstop" }
            try? await RelayerAPI.retire(id: try Data(hex: stop.id))
        } catch {
            update(stop.id) { $0.note = "The backstop fired but this phone could not close the position: \(error.localizedDescription) Close it from Positions." }
        }
    }

    // MARK: add

    /// Checks the watcher, encrypts the stop to the MXE and hands only ciphertexts to the relayer.
    /// A stop-loss gets a public disaster stop until the seal is confirmed on chain.
    func add(position: Position, account: TradingAccount, kind: HiddenStop.Kind, trigger: Decimal, size: Decimal) async -> String? {
        let key = "add:\(account.tag):\(position.coin)"
        guard !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        guard let coinIndex = IonConfig.Stops.coinIndex[position.coin] else {
            return "Hidden stops cover BTC, ETH, SOL and HYPE for now."
        }
        guard let market = app.market(position.coin), let mark = app.assetContext[position.coin]?.markPx ?? app.mids[position.coin] else {
            return "No price for \(position.coin) yet."
        }
        let long = position.isLong
        guard size > 0, size <= abs(position.size) else { return "Size must be above zero and at most the position." }
        let wrongSide = kind == .stopLoss ? (long ? trigger >= mark : trigger <= mark) : (long ? trigger <= mark : trigger >= mark)
        if wrongSide { return "That price is already past the mark, so it would fire at once." }
        let triggerE8 = Self.e8(trigger), sizeE8 = Self.e8(size)
        guard triggerE8 > 0, triggerE8 < UInt64.max, sizeE8 > 0 else { return "That price is out of range." }

        let signer: SecpKey
        let watcher: (key: Data, epoch: UInt32)
        do {
            signer = try await app.signingKey(for: account)
            try readList()
            watcher = try await verifiedWatcher()
            try await ensureTradeKey(account: account, watcherKey: watcher.key)
        } catch {
            return message(error)
        }

        var cancelKey = UInt128(0)
        withUnsafeMutableBytes(of: &cancelKey) { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        var idBytes = Data(count: 16)
        idBytes.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        var stop = HiddenStop(id: idBytes.hexString, account: account.tag, coin: position.coin, positionIsLong: long, kind: kind,
                              trigger: trigger, size: size, cancelKey: String(cancelKey), phase: .sealing, note: nil, disasterOid: nil, createdAt: .now)

        if kind == .stopLoss {
            stop.disasterOid = await placeDisasterStop(market: market, trigger: trigger, isLong: long, size: size, key: signer)
        }
        stops.insert(stop, at: 0)
        save()

        do {
            let plain = HiddenStopPlaintext(keyId: try keyId(account), coin: coinIndex, isBuy: !long, above: stop.above, reduceOnly: true,
                                            trigger: triggerE8, size: sizeE8, cancelKey: cancelKey)
            let ciphertext = try ArciumCipher.encrypt(plain.values, to: Self.mxe)
            var placed: RelayerAPI.Placed
            do {
                placed = try await RelayerAPI.addStop(id: idBytes, ciphertext: ciphertext)
            } catch {
                // A 400 can mean stored but not sealed (relayer/API.md): seal it, never add it twice.
                guard try await RelayerAPI.status(id: idBytes) == "live" else { throw error }
                placed = RelayerAPI.Placed(sealed: try await RelayerAPI.seal(id: idBytes), addSig: nil, sealSig: nil)
            }
            guard placed.sealed else {
                update(stop.id) { $0.phase = .unsealed; $0.note = "No watcher right now: the backstop and the public stop cover it." }
                return nil
            }
            try await confirmSeal(id: idBytes, epoch: watcher.epoch)
            if let oid = stop.disasterOid {
                _ = try? await app.postL1(HLActions.cancel(asset: market.index, oid: oid), key: signer)
            }
            update(stop.id) { $0.phase = .live; $0.disasterOid = nil }
            return nil
        } catch {
            update(stop.id) { $0.phase = .failed; $0.note = message(error) }
            return message(error)
        }
    }

    /// Cancel or Clear. The record holds the stop's only cancel key, so it goes only once the chain
    /// shows the stop gone or fired, whatever the phase or the relayer says.
    func cancel(_ stop: HiddenStop) async -> String? {
        let key = "cancel:\(stop.id)"
        guard !inFlight.contains(key) else { return nil }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        do {
            var status = try await chainStatus(stop.id)
            // A fire the relayer reported: its retire_stop is usually on the way.
            if status == IonConfig.Stops.statusLive, stop.phase == .fired {
                status = try await waitWhileLive(stop.id, seconds: 15)
            }
            if status == IonConfig.Stops.statusLive {
                let ciphertext = try ArciumCipher.encrypt([UInt128(stop.cancelKey)!], to: Self.mxe)
                guard try await RelayerAPI.cancelStop(id: try Data(hex: stop.id), ciphertext: ciphertext) else {
                    return "The program rejected the cancel."
                }
                status = try await waitWhileLive(stop.id, seconds: 30)
            }
            switch status {
            case nil, IonConfig.Stops.statusFired?: break
            case IonConfig.Stops.statusPending?: return "This stop is still being stored on Solana. Try again in a minute."
            default: return "The stop is still live on Solana. Try again."
            }
            if let oid = stop.disasterOid, let market = app.market(stop.coin) {
                _ = try? await app.postL1(HLActions.cancel(asset: market.index, oid: oid), key: try await app.signingKey(for: stop.tradingAccount))
            }
            stops.removeAll { $0.id == stop.id }
            save()
            return nil
        } catch {
            return message(error)
        }
    }

    // MARK: watcher checks

    /// The watcher key comes from the chain (the Config account), never from the relayer, and must
    /// carry a fresh AWS Nitro attestation of the published image (PCR0, 1, 2).
    private func verifiedWatcher() async throws -> (key: Data, epoch: UInt32) {
        guard let config = try await SolanaRPC.account(IonConfig.Stops.configPDA), config.count >= IonConfig.Stops.configWatcherEpochOffset + 4 else {
            throw APIError(message: "Could not read the stop program's settings from Solana.")
        }
        let k = IonConfig.Stops.configWatcherKeyOffset
        let key = config.subdata(in: k..<k + 32)
        let epoch = Self.u32(config, at: IonConfig.Stops.configWatcherEpochOffset)
        guard key.contains(where: { $0 != 0 }) else { throw APIError(message: "No watcher is registered. Your stop was not sent.") }
        if let attested, attested.key == key, attested.epoch == epoch, Date().timeIntervalSince(attested.at) < 600 { return (key, epoch) }
        var nonce = Data(count: 32)
        nonce.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        let doc = try await RelayerAPI.attest(nonce: nonce)
        do {
            _ = try NitroAttestation.verify(document: doc, pcrs: .production, nonce: nonce, publicKey: key, userData: nil, maxAge: 300)
        } catch {
            throw APIError(message: "Ion could not verify the watcher: \(message(error)) Your stop was not sent.")
        }
        attested = (key, epoch, .now)
        return (key, epoch)
    }

    /// After the seal, the stop account on chain must be live and sealed to the epoch just attested.
    /// Public devnet RPC can lag the relayer's, so it polls for a few seconds.
    private func confirmSeal(id: Data, epoch: UInt32) async throws {
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1.5)) }
            guard let account = try await stopAccount(id.hexString), account[IonConfig.Stops.stopStatusOffset] == IonConfig.Stops.statusLive else { continue }
            guard Self.u32(account, at: IonConfig.Stops.stopSealedEpochOffset) == epoch else {
                throw APIError(message: "The stop was sealed to a watcher Ion did not verify. The public stop stays in place.")
            }
            return
        }
        throw APIError(message: "The sealed stop did not show up on Solana. Clear it to check it and cancel it if it is live.")
    }

    /// The stop's account on devnet, read straight from the chain; nil once it is closed.
    private func stopAccount(_ id: String) async throws -> Data? {
        let program = try Base58.decode(IonConfig.Stops.programId)
        let address = try SolanaPDA.find(seeds: [Data("stop".utf8), try Data(hex: id)], programId: program).address
        guard let account = try await SolanaRPC.account(Base58.encode(address)) else { return nil }
        guard account.count >= IonConfig.Stops.stopSealedEpochOffset + 4 else { throw APIError(message: "The stop account on Solana is unreadable.") }
        return account
    }

    private func chainStatus(_ id: String) async throws -> UInt8? {
        try await stopAccount(id).map { $0[IonConfig.Stops.stopStatusOffset] }
    }

    private func waitWhileLive(_ id: String, seconds: Int) async throws -> UInt8? {
        var status = try await chainStatus(id)
        for _ in 0..<(seconds / 2) where status == IonConfig.Stops.statusLive {
            try await Task.sleep(for: .seconds(2))
            status = try await chainStatus(id)
        }
        return status
    }

    /// The account's watcher trade key: derived inside the enclave from this account's secret
    /// key_id, checked against its attestation, and approved as an agent once.
    private func ensureTradeKey(account: TradingAccount, watcherKey: Data) async throws {
        let request = try TradeKeyRequest.build(watcherPublicKey: watcherKey, keyId: try keyId(account))
        let answer = try await RelayerAPI.tradeKey(request)
        let address: String
        do {
            address = try request.check(address: answer.address, document: answer.doc, watcherPublicKey: watcherKey, pcrs: .production)
        } catch {
            throw APIError(message: "Ion could not verify the watcher's trading key: \(message(error)) Your stop was not sent.")
        }
        // Kept in the Keychain, not UserDefaults: a backed-up list of approvals would name every private address.
        let approvedKey = Self.approvedItem(account)
        if let cached = try SecretStore.get(approvedKey, context: app.sessionContext), String(decoding: cached, as: UTF8.self) == address { return }
        let nonce = app.nextNonce()
        let signature: EVMSignature
        switch account {
        case .main:
            signature = try await VaultKeyStore.withVaultKey(reason: "Let the watcher close this position") { vault in
                try HLSigner.signApproveAgent(agentAddress: address, agentName: Self.watchAgentName, nonce: nonce, vaultKey: vault)
            }
        case .shielded:
            let key = try await app.signingKey(for: account)
            signature = try HLSigner.signApproveAgent(agentAddress: address, agentName: Self.watchAgentName, nonce: nonce, vaultKey: key)
        }
        let outcome = try await app.postSigned(HLActions.approveAgent(agentAddress: address, agentName: Self.watchAgentName, nonce: nonce),
                                               nonce: nonce, signature: signature)
        if case .rejected(let text) = outcome, !text.contains("already used") {
            throw APIError(message: app.friendly(text))
        }
        try SecretStore.set(Data(address.utf8), account: approvedKey)
    }

    nonisolated static func approvedItem(_ account: TradingAccount) -> String { "stops.approved.\(account.tag)" }

    /// One secret key_id per account, so agent approvals (public) never link two accounts.
    private func keyId(_ account: TradingAccount) throws -> UInt64 {
        let item = "stops.keyid.\(account.tag)"
        if let raw = try SecretStore.get(item, context: app.sessionContext), raw.count == 8 {
            return raw.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        }
        let fresh = UInt64.random(in: 1..<UInt64.max)
        try SecretStore.set(withUnsafeBytes(of: fresh) { Data($0) }, account: item)
        return fresh
    }

    /// Sits `disasterDistance` beyond the hidden trigger, so it never fires first or shows a tighter level.
    private func placeDisasterStop(market: Market, trigger: Decimal, isLong: Bool, size: Decimal, key: SecpKey) async -> Int64? {
        let isBuy = !isLong
        let raw = Self.disasterTrigger(trigger: trigger, isLong: isLong, distance: disasterDistance)
        let triggerPx = HLWire.validPrice(raw, szDecimals: market.szDecimals, isBuy: isBuy)
        let limit = HLWire.marketLimit(mid: triggerPx, isBuy: isBuy, slippage: 0.1, szDecimals: market.szDecimals)
        let order = HLActions.Order(asset: market.index, isBuy: isBuy, price: limit, size: size, reduceOnly: true, tif: .gtc,
                                    trigger: .init(triggerPx: triggerPx, isMarket: true, tpsl: "sl"))
        guard let outcome = try? await app.postL1(HLActions.order([order]), key: key) else { return nil }
        if case .resting(let oid) = outcome { return oid }
        hlLog.error("disaster stop: \(String(describing: outcome), privacy: .public)")
        return nil
    }

    // MARK: helpers

    private func update(_ id: String, _ change: (inout HiddenStop) -> Void) {
        guard let i = stops.firstIndex(where: { $0.id == id }) else { return }
        change(&stops[i])
        save()
    }

    private func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    nonisolated static func disasterTrigger(trigger: Decimal, isLong: Bool, distance: Decimal) -> Decimal {
        isLong ? trigger * (1 - distance) : trigger * (1 + distance)
    }

    /// True once `mark` is at or past the stop's trigger on its firing side.
    nonisolated static func crossed(_ stop: HiddenStop, mark: Decimal) -> Bool {
        stop.above ? mark >= stop.trigger : mark <= stop.trigger
    }

    nonisolated static func e8(_ d: Decimal) -> UInt64 {
        NSDecimalNumber(decimal: HLWire.round(d * 100_000_000, scale: 0, mode: .plain)).uint64Value
    }

    private static func u32(_ d: Data, at offset: Int) -> UInt32 {
        d.subdata(in: offset..<offset + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
    }
}
