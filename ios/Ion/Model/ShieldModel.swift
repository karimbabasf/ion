import CryptoKit
import Foundation
import LocalAuthentication
import Observation
import OSLog

/// Keychain items that act like money keys (Shield secrets, private position keys, hidden stop
/// cancel keys): this device only, and on a device gated by user presence, read with the trading
/// session's evaluated context so one Face ID covers the session.
enum SecretStore {
    static func set(_ data: Data, account: String) throws {
        try Keychain.set(data, account: account, accessControl: try accessControl())
    }

    static func get(_ account: String, context: LAContext?) throws -> Data? {
        try Keychain.get(account, context: context)
    }

    private static func accessControl() throws -> SecAccessControl? {
        #if targetEnvironment(simulator)
        return nil
        #else
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, &error) else {
            throw KeychainError.accessControl
        }
        return access
        #endif
    }
}

/// A position opened from the private balance: a fresh Hyperliquid address funded by the pool.
struct PrivatePosition: Codable, Identifiable, Hashable, Sendable {
    enum Stage: String, Codable, Sendable { case funding, waitingForFunds, open, returning, done }

    /// The fresh address. Its key is the Keychain item `shield.pos.<address>`.
    let id: String
    let coin: String
    let isLong: Bool
    /// USDC the pool sent (one set size).
    let funding: Decimal
    var stage: Stage
    /// Set once the USDC went back to the pool treasury, so a failed credit can be retried.
    var returnedMicros: UInt64?
    let createdAt: Date
}

@MainActor
@Observable
final class ShieldModel {
    struct Secrets: Codable {
        var slotId: String
        var ownerKey: Data
        var viewKey: Data
        var depositKey: Data
        var withdrawKeys: [Data]
        var slotOpen: Bool
    }

    /// The stand-in pool treasury on Hyperliquid testnet (shield/NOTES.md). Pinned, so the bridge
    /// cannot redirect a return.
    static let treasury = "0x4d5f8dbf6fbe16b701f4580350a40d36fff8a5cc"
    private static let secretsAccount = "shield.secrets"
    private static let positionsAccount = "shield.positions"

    private unowned let app: AppModel
    private(set) var isSetUp = false
    /// Decrypted with the view key, in USDC.
    private(set) var balance: Decimal?
    /// Credits in the pool inbox the slot has not read yet.
    private(set) var unreadCredits = false
    /// Test USDC in the phone's devnet deposit wallet.
    private(set) var walletBalance: Decimal?
    private(set) var progress: String?
    private(set) var lastError: String?
    private(set) var lastWithdrawal: String?
    private(set) var positions: [PrivatePosition] = []
    /// Live Hyperliquid position and account value of each private position, polled.
    private(set) var live: [String: Position] = [:]
    private(set) var equity: [String: Decimal] = [:]

    private var secrets: Secrets?
    private var keys: [String: SecpKey] = [:]
    private var pollTask: Task<Void, Never>?
    private var absorbTask: Task<Void, Never>?

    init(app: AppModel) {
        self.app = app
        app.shield = self
    }

    private static let mxe = try! Data(hex: IonConfig.Shield.mxeX25519)
    private static func micros(_ usdc: Decimal) -> UInt64 {
        NSDecimalNumber(decimal: HLWire.round(usdc * 1_000_000, scale: 0, mode: .down)).uint64Value
    }
    private static func usdc(_ micros: UInt64) -> Decimal { Decimal(micros) / 1_000_000 }

    // MARK: lifecycle

    func load() {
        isSetUp = (try? Keychain.get(Self.secretsAccount + ".open")) != nil
        if let raw = try? Keychain.get(Self.positionsAccount), let list = try? JSONDecoder().decode([PrivatePosition].self, from: raw) {
            positions = list.filter { $0.stage != .done }
        }
        startPolling()
    }

    private func loadSecrets() throws -> Secrets {
        if let secrets { return secrets }
        guard let raw = try SecretStore.get(Self.secretsAccount, context: app.sessionContext) else {
            throw APIError(message: "Set up your private balance first.")
        }
        let s = try JSONDecoder().decode(Secrets.self, from: raw)
        secrets = s
        return s
    }

    private func save(_ s: Secrets) throws {
        try SecretStore.set(try JSONEncoder().encode(s), account: Self.secretsAccount)
        secrets = s
    }

    private func savePositions() {
        try? Keychain.set(try JSONEncoder().encode(positions), account: Self.positionsAccount)
    }

    func positionKey(_ address: String) throws -> SecpKey? {
        if let k = keys[address] { return k }
        guard let raw = try SecretStore.get("shield.pos.\(address)", context: app.sessionContext) else { return nil }
        let key = try SecpKey(rawRepresentation: raw)
        guard key.address == address else { throw VaultError.corrupt }
        keys[address] = key
        return key
    }

    /// Runs one Shield action with a progress line and a plain error.
    private func run(_ label: String, _ work: () async throws -> Void) async {
        guard progress == nil else { return }
        progress = label
        lastError = nil
        defer { progress = nil }
        do {
            guard await app.unlockTrading() else { throw APIError(message: "Unlock with Face ID first.") }
            try await work()
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            hlLog.error("shield: \(self.lastError ?? "", privacy: .public)")
        }
    }

    // MARK: private balance

    /// Makes the slot keys, then opens the slot with its cursor at the inbox's current end.
    func setUp() async {
        await run("Setting up your private balance\u{2026}") {
            var s: Secrets
            // Only a missing item makes new keys; a failed read must never overwrite slot keys.
            if let raw = try SecretStore.get(Self.secretsAccount, context: app.sessionContext) {
                s = try JSONDecoder().decode(Secrets.self, from: raw)
                secrets = s
            } else {
                var id = UInt128(0)
                withUnsafeMutableBytes(of: &id) { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
                s = Secrets(slotId: String(id), ownerKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                            viewKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                            depositKey: Curve25519.Signing.PrivateKey().rawRepresentation, withdrawKeys: [], slotOpen: false)
                try save(s)
            }
            if !s.slotOpen {
                let info = try await ShieldAPI.info()
                guard (info["mxe_x25519"] as? String) == IonConfig.Shield.mxeX25519 else {
                    throw APIError(message: "The Shield relayer reports a different encryption key. Nothing was sent.")
                }
                // A few entries back (docs/shield.md, Timing): the slot's first read must not cover only the next deposit.
                let cursor = UInt32(max(0, (info["inbox_count"] as? Int ?? 0) - Int.random(in: 2...6)))
                let view = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: s.viewKey)
                let viewPub = view.publicKey.rawRepresentation
                let nonce = UInt128(UInt64.random(in: 1..<UInt64.max))
                let zero = try ArciumCipher.encrypt([0], sharedSecret: try ArciumCipher.sharedSecret(view, peer: Self.mxe), nonce: nonce)[0]
                let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
                let slotId = UInt128(s.slotId)!
                let prepared = try await ShieldAPI.prepare("open_slot", [
                    "slot_id": s.slotId, "view_pub": viewPub.hexString, "nonce": String(nonce), "zero_ct": zero.hexString,
                    "owner": owner.publicKey.rawRepresentation.hexString, "cursor": Int(cursor),
                ])
                let fixed: [(offset: Int, bytes: Data)] = [(8, Borsh.u128(slotId)), (24, viewPub), (56, Borsh.u128(nonce)), (72, zero), (104, Borsh.u32(cursor))]
                try await signAndSubmit(prepared, key: owner, expect: ShieldTxExpectation(
                    discriminator: [25, 211, 67, 129, 17, 183, 204, 39], dataLength: 108, fixed: fixed))
                s.slotOpen = true
                try save(s)
            }
            try Keychain.set(Data([1]), account: Self.secretsAccount + ".open")
            isSetUp = true
            try await refreshNow()
        }
    }

    func refresh() async {
        guard isSetUp, progress == nil else { return }
        do { try await refreshNow() } catch { lastError = (error as? LocalizedError)?.errorDescription }
        if unreadCredits, absorbTask == nil { absorbLater() }
    }

    private func refreshNow() async throws {
        let s = try loadSecrets()
        let slot = try await ShieldAPI.slot(UInt128(s.slotId)!)
        if slot["exists"] as? Bool == true, let ctHex = slot["balance_ct"] as? String, let nonceText = slot["nonce"] as? String,
           let nonce = UInt128(nonceText) {
            let view = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: s.viewKey)
            let value = try ArciumCipher.decrypt([try Data(hex: ctHex)], sharedSecret: try ArciumCipher.sharedSecret(view, peer: Self.mxe), nonce: nonce)[0]
            guard let micros = UInt64(exactly: value) else { throw APIError(message: "Your private balance could not be read. Refresh to try again.") }
            balance = Self.usdc(micros)
            unreadCredits = (slot["cursor"] as? Int ?? 0) < (slot["inbox_count"] as? Int ?? 0)
        }
        let depositPub = try Curve25519.Signing.PrivateKey(rawRepresentation: s.depositKey).publicKey.rawRepresentation
        let wallet = try await ShieldAPI.wallet(depositPub)
        walletBalance = Self.usdc(UInt64(wallet["amount"] as? String ?? "0") ?? 0)
    }

    /// Reads every unread inbox window into the slot (one Arcium computation per 8 entries).
    private func absorbAll() async throws {
        let s = try loadSecrets()
        let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
        for _ in 0..<64 {
            let slot = try await ShieldAPI.slot(UInt128(s.slotId)!)
            guard (slot["cursor"] as? Int ?? 0) < (slot["inbox_count"] as? Int ?? 0) else { break }
            let prepared = try await ShieldAPI.prepare("absorb", ["slot_id": s.slotId, "owner": owner.publicKey.rawRepresentation.hexString])
            let r = try await signAndSubmit(prepared, key: owner, expect: ShieldTxExpectation(
                discriminator: [121, 23, 131, 56, 87, 131, 143, 148], dataLength: 16, fixed: []))
            guard r["state"] as? String == "done" else { throw APIError(message: "Reading pool credits failed (\(r["state"] ?? "unknown")).") }
        }
        try await refreshNow()
    }

    /// Reads new credits after a random 20 to 60 s pause, so on chain the slot's read never follows
    /// its own deposit or return at once (that timing would link the depositor to the slot).
    private func absorbLater() {
        absorbTask?.cancel()
        absorbTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Int.random(in: 20...60)))
            guard let self, !Task.isCancelled else { return }
            defer { self.absorbTask = nil }
            guard self.progress == nil else { return }
            self.progress = "Reading pool credits\u{2026}"
            defer { self.progress = nil }
            do { try await self.absorbAll() } catch {
                self.lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    @discardableResult
    private func signAndSubmit(_ p: ShieldAPI.Prepared, key: Curve25519.Signing.PrivateKey, expect: ShieldTxExpectation) async throws -> [String: Any] {
        try ShieldTxCheck.verify(p.message, signer: key.publicKey.rawRepresentation, expect: expect)
        return try await ShieldAPI.submit(p, signature: try key.signature(for: p.message))
    }

    /// Devnet only: test USDC into the deposit wallet from the stand-in mint.
    func getTestUSDC() async {
        await run("Getting test USDC\u{2026}") {
            let s = try loadSecrets()
            try await ShieldAPI.faucet(try Curve25519.Signing.PrivateKey(rawRepresentation: s.depositKey).publicKey.rawRepresentation)
            try await refreshNow()
        }
    }

    func deposit(_ amount: Decimal) async {
        await run("Depositing \(Fmt.usd(amount))\u{2026}") {
            let s = try loadSecrets()
            let micros = Self.micros(amount)
            guard micros > 0 else { throw APIError(message: "Enter an amount.") }
            let depositor = try Curve25519.Signing.PrivateKey(rawRepresentation: s.depositKey)
            let enc = try ArciumCipher.encrypt([UInt128(s.slotId)!], to: Self.mxe)
            let prepared = try await ShieldAPI.prepare("deposit", [
                "depositor": depositor.publicKey.rawRepresentation.hexString, "amount": String(micros),
                "pubkey": enc.publicKey.hexString, "nonce": String(enc.nonce), "ct": enc.ciphertexts[0].hexString,
            ])
            let r = try await signAndSubmit(prepared, key: depositor, expect: ShieldTxExpectation(
                discriminator: [242, 35, 198, 137, 82, 225, 242, 182], dataLength: 104,
                fixed: [(16, Borsh.u64(micros)), (24, enc.publicKey), (56, Borsh.u128(enc.nonce)), (72, enc.ciphertexts[0])]))
            guard r["state"] as? String == "done" else { throw APIError(message: "The deposit did not go through. Your test USDC is still in the devnet wallet; try again.") }
            try await refreshNow()
            absorbLater()
        }
    }

    /// Pays out to a fresh Solana address this phone keeps, never to the deposit wallet.
    func withdraw(_ amount: Decimal) async {
        await run("Withdrawing \(Fmt.usd(amount))\u{2026}") {
            var s = try loadSecrets()
            let micros = Self.micros(amount)
            guard micros > 0 else { throw APIError(message: "Enter an amount.") }
            try await absorbAll()
            guard let balance, amount <= balance else { throw APIError(message: "That is more than your private balance.") }
            let recipient = Curve25519.Signing.PrivateKey()
            s.withdrawKeys.append(recipient.rawRepresentation)
            try save(s)
            let recipientPub = recipient.publicKey.rawRepresentation
            let ata = try SolanaPDA.find(seeds: [recipientPub, try Base58.decode(IonConfig.Solana.tokenProgram), try Base58.decode(IonConfig.Shield.mint)],
                                         programId: try Base58.decode(IonConfig.Solana.associatedTokenProgram)).address
            let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
            let prepared = try await ShieldAPI.prepare("withdraw", [
                "slot_id": s.slotId, "owner": owner.publicKey.rawRepresentation.hexString, "amount": String(micros), "recipient_owner": recipientPub.hexString,
            ])
            let r = try await signAndSubmit(prepared, key: owner, expect: ShieldTxExpectation(
                discriminator: [183, 18, 70, 156, 148, 109, 161, 34], dataLength: 24, fixed: [(16, Borsh.u64(micros))], accounts: [(5, ata)]))
            guard r["state"] as? String == "done", (r["valid"] as? Int) == 1 else { throw APIError(message: "The pool refused the withdrawal. Refresh your private balance and try a smaller amount.") }
            lastWithdrawal = "\(Fmt.usd(amount)) sent to new address \(Base58.encode(recipientPub).prefix(6))\u{2026}"
            try await refreshNow()
        }
    }

    // MARK: private positions

    /// Funds a fresh address with one set size, waits for the batch to release, then opens the
    /// position from that address with its own key.
    func openPrivate(coin: String, isBuy: Bool, notional: Decimal, funding: Decimal) async {
        await run("Funding a private position\u{2026}") {
            let s = try loadSecrets()
            try await absorbAll()
            guard let balance, funding <= balance else { throw APIError(message: "Your private balance is below \(Fmt.usd(funding)).") }
            let key = try SecpKey.generate()
            try SecretStore.set(key.rawRepresentation, account: "shield.pos.\(key.address)")
            keys[key.address] = key
            var position = PrivatePosition(id: key.address, coin: coin, isLong: isBuy, funding: funding, stage: .funding, returnedMicros: nil, createdAt: .now)
            positions.insert(position, at: 0)
            savePositions()
            let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
            let micros = Self.micros(funding)
            let prepared = try await ShieldAPI.prepare("fund_request", [
                "slot_id": s.slotId, "owner": owner.publicKey.rawRepresentation.hexString, "size": String(micros), "destination": key.address,
            ])
            let r = try await signAndSubmit(prepared, key: owner, expect: ShieldTxExpectation(
                discriminator: [145, 125, 75, 220, 106, 114, 246, 19], dataLength: 52,
                fixed: [(16, Borsh.u64(micros)), (24, try Data(hex: key.address))]))
            guard r["state"] as? String == "done", (r["valid"] as? Int) == 1 else {
                update(position.id) { $0.stage = .done }
                throw APIError(message: "The pool did not approve this funding. Check that your private balance covers the size, then try again.")
            }
            update(position.id) { $0.stage = .waitingForFunds }
            progress = "Waiting for the pool's next batch\u{2026}"
            try await refreshNow()
            // Fundings leave in batches (30 s windows on the test pool), then the stand-in pays.
            var arrived = false
            for _ in 0..<90 {
                if let state = try? await HLHTTP.clearinghouse(user: key.address), state.0.withdrawable > 0 { arrived = true; break }
                try await Task.sleep(for: .seconds(2))
            }
            guard arrived else { throw APIError(message: "The funding has not arrived yet. Close it from Positions to return the funds to your private balance.") }
            progress = "Opening \(coin)\u{2026}"
            await app.placeOrder(isBuy: isBuy, notional: notional, limitPrice: nil, tappedAt: .now, coin: coin, account: .shielded(key.address))
            position.stage = .open
            update(position.id) { $0.stage = .open }
            await pollOnce()
        }
    }

    /// Closes the position, sends the address's USDC back to the pool and credits it to this
    /// phone's slot by encrypted id, signed by the position's own key.
    func closePrivate(_ id: String) async {
        await run("Closing and returning funds\u{2026}") {
            guard let key = try positionKey(id), let p = positions.first(where: { $0.id == id }) else {
                throw APIError(message: "This private position's key is missing.")
            }
            // Hyperliquid's own state, never the polled cache: a stale "no position" would send only the
            // free margin and delete the key of an address that still holds a position.
            var state = try await Self.state(id)
            if state.1.contains(where: { $0.size != 0 }) {
                for open in state.1 where open.size != 0 { await app.close(open, tappedAt: .now, account: .shielded(id)) }
                for _ in 0..<10 where state.1.contains(where: { $0.size != 0 }) {
                    try await Task.sleep(for: .seconds(1))
                    state = try await Self.state(id)
                }
                guard !state.1.contains(where: { $0.size != 0 }) else { throw APIError(message: "The position did not close. Try again.") }
            }
            live[id] = nil
            var micros = p.returnedMicros ?? 0
            if p.returnedMicros == nil {
                micros = Self.micros(state.0.withdrawable)
                guard micros > 0 else { throw APIError(message: "Nothing is on this address. If the pool approved the funding it lands within a minute; if not, nothing was spent.") }
                // Saved before sending: if the answer is lost, the next tap credits the transfer instead of finding nothing.
                update(id) { $0.stage = .returning; $0.returnedMicros = micros }
                let amount = HLWire.string(Self.usdc(micros))
                let time = app.nextNonce()
                let signature = try key.sign(digest: HLSigner.usdSendDigest(destination: Self.treasury, amount: amount, time: time))
                let outcome = try await app.postSigned(HLActions.usdSend(destination: Self.treasury, amount: amount, time: time), nonce: time, signature: signature)
                if case .rejected(let message) = outcome {
                    update(id) { $0.stage = .open; $0.returnedMicros = nil }
                    throw APIError(message: app.friendly(message))
                }
            }
            do {
                try await credit(micros: micros, key: key)
            } catch let e as APIError where e.message.hasPrefix("No uncredited transfer") {
                // The transfer never landed: with the funds still on the address, the next tap sends them again.
                if let now = try? await HLHTTP.clearinghouse(user: id), Self.micros(now.0.withdrawable) >= micros {
                    update(id) { $0.stage = .open; $0.returnedMicros = nil }
                }
                throw e
            }
            // The key stays while anything is left on the address.
            var after = try await Self.state(id)
            for _ in 0..<3 where after.0.accountValue >= Decimal(string: "0.01")! {
                try await Task.sleep(for: .seconds(1))
                after = try await Self.state(id)
            }
            guard !after.1.contains(where: { $0.size != 0 }), after.0.accountValue < Decimal(string: "0.01")! else {
                update(id) { $0.stage = .open; $0.returnedMicros = nil }
                throw APIError(message: "Part of the funds is still on this address. Tap Return funds again.")
            }
            update(id) { $0.stage = .done }
            positions.removeAll { $0.id == id }
            savePositions()
            Keychain.delete("shield.pos.\(id)")
            Keychain.delete(StopsModel.approvedItem(.shielded(id)))
            keys[id] = nil
            try await refreshNow()
            absorbLater()
        }
    }

    private static func state(_ address: String) async throws -> (AccountSummary, [Position]) {
        guard let state = try await HLHTTP.clearinghouse(user: address) else { throw APIError(message: "Hyperliquid did not answer.") }
        return state
    }

    private func credit(micros: UInt64, key: SecpKey) async throws {
        let s = try loadSecrets()
        let enc = try ArciumCipher.encrypt([UInt128(s.slotId)!], to: Self.mxe)
        let message = Self.returnMessage(pool: try Base58.decode(IonConfig.Shield.pool), micros: micros, encrypted: enc)
        let sig = try key.sign(digest: Keccak256.hash(message))
        let body: [String: Any] = [
            "amount": String(micros), "pubkey": enc.publicKey.hexString, "nonce": String(enc.nonce), "ct": enc.ciphertexts[0].hexString,
            "destination": key.address, "signature": (sig.r + sig.s).hexString, "recovery_id": Int(sig.v) - 27,
        ]
        // Hyperliquid's ledger can lag the transfer by a second or two.
        for attempt in 0..<10 {
            do {
                let r = try await ShieldAPI.closeCredit(body)
                guard r["state"] as? String == "done" else { throw APIError(message: "The pool has not credited the return yet. Tap Return funds again; the transfer is recorded and is credited once.") }
                return
            } catch let e as APIError where e.message.hasPrefix("No uncredited transfer") && attempt < 9 {
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The bytes the funded address signs to claim a return (shield/relayer `returnMessage`).
    nonisolated static func returnMessage(pool: Data, micros: UInt64, encrypted: ArciumCiphertext) -> Data {
        var message = Data("ion-shield close_credit v1".utf8)
        message.append(pool)
        message.append(Borsh.u64(micros))
        message.append(encrypted.publicKey)
        message.append(Borsh.u128(encrypted.nonce))
        message.append(encrypted.ciphertexts[0])
        return message
    }

    private func update(_ id: String, _ change: (inout PrivatePosition) -> Void) {
        guard let i = positions.firstIndex(where: { $0.id == id }) else { return }
        change(&positions[i])
        savePositions()
    }

    // MARK: polling

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func pollOnce() async {
        for p in positions where p.stage == .open || p.stage == .waitingForFunds || p.stage == .returning {
            guard let state = try? await HLHTTP.clearinghouse(user: p.id) else { continue }
            equity[p.id] = state.0.accountValue
            live[p.id] = state.1.first { $0.coin == p.coin && $0.size != 0 }
        }
    }
}
