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
        /// Set once public RPC showed the slot on chain with this phone's owner and view key.
        /// Deposits wait for it (security review C2).
        var slotVerified: Bool? = nil
    }

    /// The Slot account as the Shield program stores it (`Slot` in shield/programs/ion_shield/src/lib.rs).
    struct SlotAccount: Equatable {
        let pool: Data
        let slotId: UInt128
        let owner: Data
        let viewKey: Data
        let nonce: UInt128
        let balanceCt: Data
        let cursor: UInt32

        static let discriminator = Data(SHA256.hash(data: Data("account:Slot".utf8)).prefix(8))
        /// 8 discriminator + 183 bytes of fields.
        static let size = 191

        static func parse(_ data: Data) throws -> SlotAccount {
            let b = [UInt8](data)
            guard b.count >= size, Data(b[0..<8]) == discriminator else { throw APIError(message: "The slot account on Solana is unreadable.") }
            func u128(_ o: Int) -> UInt128 { Data(b[o..<o + 16]).withUnsafeBytes { $0.loadUnaligned(as: UInt128.self) }.littleEndian }
            return SlotAccount(pool: Data(b[8..<40]), slotId: u128(40), owner: Data(b[56..<88]), viewKey: Data(b[88..<120]),
                               nonce: u128(120), balanceCt: Data(b[136..<168]),
                               cursor: Data(b[168..<172]).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        }

        /// The slot this phone opened: the pinned pool, its slot id, its signing key and its view key.
        func belongs(pool: Data, slotId: UInt128, owner: Data, viewKey: Data) -> Bool {
            self.pool == pool && self.slotId == slotId && self.owner == owner && self.viewKey == viewKey
        }
    }

    /// Shown wherever the private balance would be: this network has no live Shield deployment.
    nonisolated static let offMessage = "The private balance is not live on mainnet yet."
    private static let secretsAccount = "shield.secrets"
    private static let positionsAccount = "shield.positions"

    private unowned let app: AppModel
    /// This network's Shield values; nil when Shield is off here (mainnet today).
    let config: ShieldConfig?
    var isAvailable: Bool { config != nil }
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

    init(app: AppModel, config: ShieldConfig? = NetworkProfile.current.shield.live) {
        self.app = app
        self.config = config
        app.shield = self
    }

    /// The live deployment, or the reason there is none. Every Shield action starts here, so no
    /// path can reach another network's values.
    private func deployed() throws -> ShieldConfig {
        guard let config else { throw APIError(message: Self.offMessage) }
        return config
    }

    private func mxe() throws -> Data { try Data(hex: try deployed().mxeX25519) }
    private static func micros(_ usdc: Decimal) -> UInt64 {
        NSDecimalNumber(decimal: HLWire.round(usdc * 1_000_000, scale: 0, mode: .down)).uint64Value
    }
    private static func usdc(_ micros: UInt64) -> Decimal { Decimal(micros) / 1_000_000 }

    nonisolated static func slotAddress(_ slotId: UInt128, in config: ShieldConfig) throws -> Data {
        try SolanaPDA.find(seeds: [Data("slot".utf8), try Base58.decode(config.pool), Borsh.u128(slotId)],
                           programId: try Base58.decode(config.programId)).address
    }

    nonisolated static func ata(owner: Data, in config: ShieldConfig) throws -> Data {
        try SolanaPDA.find(seeds: [owner, try Base58.decode(IonConfig.Solana.tokenProgram), try Base58.decode(config.mint)],
                           programId: try Base58.decode(IonConfig.Solana.associatedTokenProgram)).address
    }

    /// Accounts the phone pins in every slot instruction it signs (security review C2): its own key
    /// as the owner (position 1), the pool (2) and its own slot (4). open_slot, absorb, fund_request
    /// and withdraw share that order, so the bridge cannot make another key the owner.
    nonisolated static func slotPins(owner: Data, slotId: UInt128, in config: ShieldConfig) throws -> [(position: Int, key: Data)] {
        [(1, owner), (2, try Base58.decode(config.pool)), (4, try slotAddress(slotId, in: config))]
    }

    /// What the phone signs for open_slot: its own arguments byte for byte and its own key, pool and
    /// slot in the account list.
    nonisolated static func openSlotExpectation(owner: Data, slotId: UInt128, viewPub: Data, nonce: UInt128, zero: Data, cursor: UInt32, in config: ShieldConfig) throws -> ShieldTxExpectation {
        ShieldTxExpectation(discriminator: [25, 211, 67, 129, 17, 183, 204, 39], dataLength: 108,
                            fixed: [(8, Borsh.u128(slotId)), (24, viewPub), (56, Borsh.u128(nonce)), (72, zero), (104, Borsh.u32(cursor))],
                            accounts: try slotPins(owner: owner, slotId: slotId, in: config))
    }

    nonisolated static func fundExpectation(owner: Data, slotId: UInt128, size: UInt64, destination: Data, in config: ShieldConfig) throws -> ShieldTxExpectation {
        ShieldTxExpectation(discriminator: [145, 125, 75, 220, 106, 114, 246, 19], dataLength: 52,
                            fixed: [(16, Borsh.u64(size)), (24, destination)], accounts: try slotPins(owner: owner, slotId: slotId, in: config))
    }

    nonisolated static func belongs(_ slot: SlotAccount, _ s: Secrets, in config: ShieldConfig) throws -> Bool {
        let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey).publicKey.rawRepresentation
        let view = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: s.viewKey).publicKey.rawRepresentation
        guard let id = UInt128(s.slotId) else { return false }
        return slot.belongs(pool: try Base58.decode(config.pool), slotId: id, owner: owner, viewKey: view)
    }

    nonisolated static func freshSecrets() -> Secrets {
        var id = UInt128(0)
        withUnsafeMutableBytes(of: &id) { _ = SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        return Secrets(slotId: String(id), ownerKey: Curve25519.Signing.PrivateKey().rawRepresentation,
                       viewKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation,
                       depositKey: Curve25519.Signing.PrivateKey().rawRepresentation, withdrawKeys: [], slotOpen: false)
    }

    /// The slot account at this phone's slot address, from public RPC; nil until it exists.
    private func chainSlot(_ s: Secrets) async throws -> SlotAccount? {
        let config = try deployed()
        guard let id = UInt128(s.slotId) else { throw VaultError.corrupt }
        guard let info = try await SolanaRPC.accountInfo(Base58.encode(try Self.slotAddress(id, in: config))),
              info.owner == config.programId else { return nil }
        return try SlotAccount.parse(info.data)
    }

    /// Entries written to the pool inbox: 4 bytes of the inbox account, read from public RPC.
    nonisolated static func inboxCount(in config: ShieldConfig) async throws -> UInt32 {
        guard let info = try await SolanaRPC.accountInfo(config.inbox, slice: 40..<44),
              info.owner == config.programId, info.data.count == 4 else {
            throw APIError(message: "Could not read the pool's inbox from Solana.")
        }
        return info.data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
    }

    // MARK: lifecycle

    func load() {
        // Off on this network: nothing to read, poll or watch.
        guard isAvailable else { return }
        isSetUp = (try? Keychain.get(Self.secretsAccount + ".open")) != nil
        if let raw = try? Keychain.get(Self.positionsAccount), let list = try? JSONDecoder().decode([PrivatePosition].self, from: raw) {
            positions = list.filter { $0.stage != .done }
        }
        watchPositionMarks()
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
        watchPositionMarks()
    }

    /// Private positions' coins stay on the mark feed, for their hidden stops (security review I6).
    private func watchPositionMarks() {
        app.watchMarks(Set(positions.filter { $0.stage != .done }.map(\.coin)), as: "private")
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
            _ = try deployed()
            guard await app.unlockTrading() else { throw APIError(message: "Unlock with \(ThisDevice.biometry) first.") }
            try await work()
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            hlLog.error("shield: \(self.lastError ?? "", privacy: .public)")
        }
    }

    // MARK: private balance

    /// Makes the slot keys, then opens the slot with its cursor a few entries before the inbox's end.
    /// The slot counts as open only once public RPC shows it with this phone's owner and view key.
    func setUp() async {
        await run("Setting up your private balance\u{2026}") {
            var s: Secrets
            // Only a missing item makes new keys; a failed read must never overwrite slot keys.
            if let raw = try SecretStore.get(Self.secretsAccount, context: app.sessionContext) {
                s = try JSONDecoder().decode(Secrets.self, from: raw)
                secrets = s
            } else {
                s = Self.freshSecrets()
                try save(s)
            }
            if !s.slotOpen {
                if let existing = try await chainSlot(s) {
                    // An earlier answer was lost, or someone else took this slot id first.
                    guard try Self.belongs(existing, s, in: try deployed()) else { try restartSetUp() }
                } else {
                    try await openSlot(s)
                    for attempt in 0..<10 {
                        if attempt > 0 { try await Task.sleep(for: .seconds(1.5)) }
                        guard let slot = try await chainSlot(s) else { continue }
                        guard try Self.belongs(slot, s, in: try deployed()) else { try restartSetUp() }
                        break
                    }
                    guard try await chainSlot(s) != nil else { throw APIError(message: "The new slot did not show up on Solana. Try again.") }
                }
                s.slotOpen = true
                s.slotVerified = true
                try save(s)
            }
            try Keychain.set(Data([1]), account: Self.secretsAccount + ".open")
            isSetUp = true
            try await refreshSlot()
        }
    }

    private func openSlot(_ s: Secrets) async throws {
        let config = try deployed()
        let info = try await ShieldAPI.info()
        guard (info["mxe_x25519"] as? String) == config.mxeX25519 else {
            throw APIError(message: "The Shield relayer reports a different encryption key. Nothing was sent.")
        }
        // A few entries back (docs/shield.md, Timing): the slot's first read must not cover only the next deposit.
        let count = Int(try await Self.inboxCount(in: config))
        let cursor = UInt32(max(0, count - Int.random(in: 2...6)))
        let view = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: s.viewKey)
        let viewPub = view.publicKey.rawRepresentation
        let nonce = UInt128(UInt64.random(in: 1..<UInt64.max))
        let zero = try ArciumCipher.encrypt([0], sharedSecret: try ArciumCipher.sharedSecret(view, peer: try mxe()), nonce: nonce)[0]
        let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
        let ownerPub = owner.publicKey.rawRepresentation
        guard let slotId = UInt128(s.slotId) else { throw VaultError.corrupt }
        let prepared = try await ShieldAPI.prepare("open_slot", [
            "slot_id": s.slotId, "view_pub": viewPub.hexString, "nonce": String(nonce), "zero_ct": zero.hexString,
            "owner": ownerPub.hexString, "cursor": Int(cursor),
        ])
        try await signAndSubmit(prepared, key: owner, expect: try Self.openSlotExpectation(
            owner: ownerPub, slotId: slotId, viewPub: viewPub, nonce: nonce, zero: zero, cursor: cursor, in: config))
    }

    /// The slot id is held on chain by a slot this phone does not control. Nothing can have been
    /// deposited (deposits wait for a verified slot), so start again with fresh keys.
    private func restartSetUp() throws -> Never {
        try? save(Self.freshSecrets())
        throw APIError(message: "That slot on Solana is not controlled by this \(ThisDevice.name), so nothing was deposited. Tap Set up again.")
    }

    /// Pull to refresh and the card: the private balance only. The deposit wallet is read on its own
    /// screen (security review I7: never both in one flow).
    func refresh() async {
        guard isSetUp, progress == nil else { return }
        do { try await refreshSlot() } catch { lastError = (error as? LocalizedError)?.errorDescription }
        if unreadCredits, absorbTask == nil { absorbLater() }
    }

    /// The slot's balance and cursor from public devnet RPC, never from the bridge, after checking
    /// the slot is still this phone's.
    private func refreshSlot() async throws {
        var s = try loadSecrets()
        guard let slot = try await chainSlot(s) else { return }
        guard try Self.belongs(slot, s, in: try deployed()) else {
            s.slotVerified = false
            try? save(s)
            throw APIError(message: "Your private balance slot on Solana is not controlled by this \(ThisDevice.name). Do not deposit.")
        }
        if s.slotVerified != true {
            s.slotVerified = true
            try save(s)
        }
        let view = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: s.viewKey)
        let value = try ArciumCipher.decrypt([slot.balanceCt], sharedSecret: try ArciumCipher.sharedSecret(view, peer: try mxe()), nonce: slot.nonce)[0]
        guard let micros = UInt64(exactly: value) else { throw APIError(message: "Your private balance could not be read. Refresh to try again.") }
        balance = Self.usdc(micros)
        unreadCredits = slot.cursor < (try await Self.inboxCount(in: try deployed()))
    }

    /// The deposit wallet's test USDC, from public devnet RPC (deposit screen only).
    func refreshWallet() async {
        guard isSetUp else { return }
        do { try await readWallet() } catch { lastError = (error as? LocalizedError)?.errorDescription }
    }

    private func readWallet() async throws {
        let s = try loadSecrets()
        let pub = try Curve25519.Signing.PrivateKey(rawRepresentation: s.depositKey).publicKey.rawRepresentation
        walletBalance = Self.usdc(try await SolanaRPC.tokenAmount(Base58.encode(try Self.ata(owner: pub, in: try deployed()))))
    }

    /// Reads every unread inbox window into the slot (one Arcium computation per 8 entries).
    private func absorbAll() async throws {
        let config = try deployed()
        let s = try loadSecrets()
        let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
        let ownerPub = owner.publicKey.rawRepresentation
        guard let slotId = UInt128(s.slotId) else { throw VaultError.corrupt }
        for _ in 0..<64 {
            guard let slot = try await chainSlot(s), try Self.belongs(slot, s, in: config) else {
                throw APIError(message: "Your private balance slot could not be read from Solana.")
            }
            guard slot.cursor < (try await Self.inboxCount(in: config)) else { break }
            let prepared = try await ShieldAPI.prepare("absorb", ["slot_id": s.slotId, "owner": ownerPub.hexString])
            let r = try await signAndSubmit(prepared, key: owner, expect: ShieldTxExpectation(
                discriminator: [121, 23, 131, 56, 87, 131, 143, 148], dataLength: 16, fixed: [],
                accounts: try Self.slotPins(owner: ownerPub, slotId: slotId, in: config)))
            guard r["state"] as? String == "done" else { throw APIError(message: "Reading pool credits failed (\(r["state"] ?? "unknown")).") }
            // Public RPC can trail the bridge's node by a few seconds.
            for _ in 0..<10 {
                if let now = try await chainSlot(s), now.cursor > slot.cursor { break }
                try await Task.sleep(for: .seconds(1))
            }
        }
        try await refreshSlot()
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
        try ShieldTxCheck.verify(p.message, signer: key.publicKey.rawRepresentation, expect: expect, program: try deployed().programId)
        return try await ShieldAPI.submit(p, signature: try key.signature(for: p.message))
    }

    /// Devnet only: test USDC into the deposit wallet from the stand-in mint.
    func getTestUSDC() async {
        await run("Getting test USDC\u{2026}") {
            let s = try loadSecrets()
            try await ShieldAPI.faucet(try Curve25519.Signing.PrivateKey(rawRepresentation: s.depositKey).publicKey.rawRepresentation)
            try await readWallet()
        }
    }

    func deposit(_ amount: Decimal) async {
        await run("Depositing \(Fmt.usd(amount))\u{2026}") {
            let s = try loadSecrets()
            let micros = Self.micros(amount)
            guard micros > 0 else { throw APIError(message: "Enter an amount.") }
            guard s.slotVerified == true else {
                throw APIError(message: "Refresh your private balance first: Ion checks on Solana that the slot is yours before any deposit.")
            }
            let depositor = try Curve25519.Signing.PrivateKey(rawRepresentation: s.depositKey)
            let enc = try ArciumCipher.encrypt([UInt128(s.slotId)!], to: try mxe())
            let prepared = try await ShieldAPI.prepare("deposit", [
                "depositor": depositor.publicKey.rawRepresentation.hexString, "amount": String(micros),
                "pubkey": enc.publicKey.hexString, "nonce": String(enc.nonce), "ct": enc.ciphertexts[0].hexString,
            ])
            let r = try await signAndSubmit(prepared, key: depositor, expect: ShieldTxExpectation(
                discriminator: [242, 35, 198, 137, 82, 225, 242, 182], dataLength: 104,
                fixed: [(16, Borsh.u64(micros)), (24, enc.publicKey), (56, Borsh.u128(enc.nonce)), (72, enc.ciphertexts[0])],
                accounts: [(1, depositor.publicKey.rawRepresentation), (3, try Base58.decode(try deployed().pool))]))
            guard r["state"] as? String == "done" else { throw APIError(message: "The deposit did not go through. Your test USDC is still in the devnet wallet; try again.") }
            try await readWallet()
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
            let ata = try Self.ata(owner: recipientPub, in: try deployed())
            let owner = try Curve25519.Signing.PrivateKey(rawRepresentation: s.ownerKey)
            guard let slotId = UInt128(s.slotId) else { throw VaultError.corrupt }
            let prepared = try await ShieldAPI.prepare("withdraw", [
                "slot_id": s.slotId, "owner": owner.publicKey.rawRepresentation.hexString, "amount": String(micros), "recipient_owner": recipientPub.hexString,
            ])
            let r = try await signAndSubmit(prepared, key: owner, expect: ShieldTxExpectation(
                discriminator: [183, 18, 70, 156, 148, 109, 161, 34], dataLength: 24, fixed: [(16, Borsh.u64(micros))],
                accounts: try Self.slotPins(owner: owner.publicKey.rawRepresentation, slotId: slotId, in: try deployed()) + [(5, ata)]))
            guard r["state"] as? String == "done", (r["valid"] as? Int) == 1 else { throw APIError(message: "The pool refused the withdrawal. Refresh your private balance and try a smaller amount.") }
            lastWithdrawal = "\(Fmt.usd(amount)) sent to new address \(Base58.encode(recipientPub).prefix(6))\u{2026}"
            try await refreshSlot()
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
            guard let slotId = UInt128(s.slotId) else { throw VaultError.corrupt }
            let micros = Self.micros(funding)
            let prepared = try await ShieldAPI.prepare("fund_request", [
                "slot_id": s.slotId, "owner": owner.publicKey.rawRepresentation.hexString, "size": String(micros), "destination": key.address,
            ])
            let r = try await signAndSubmit(prepared, key: owner, expect: try Self.fundExpectation(
                owner: owner.publicKey.rawRepresentation, slotId: slotId, size: micros, destination: try Data(hex: key.address), in: try deployed()))
            guard r["state"] as? String == "done", (r["valid"] as? Int) == 1 else {
                update(position.id) { $0.stage = .done }
                throw APIError(message: "The pool did not approve this funding. Check that your private balance covers the size, then try again.")
            }
            update(position.id) { $0.stage = .waitingForFunds }
            progress = "Waiting for the pool's next batch\u{2026}"
            try await refreshSlot()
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
                let treasury = try deployed().treasury
                let signature = try key.sign(digest: HLSigner.usdSendDigest(destination: treasury, amount: amount, time: time))
                let outcome = try await app.postSigned(HLActions.usdSend(destination: treasury, amount: amount, time: time), nonce: time, signature: signature)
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
            try await refreshSlot()
            absorbLater()
        }
    }

    private static func state(_ address: String) async throws -> (AccountSummary, [Position]) {
        guard let state = try await HLHTTP.clearinghouse(user: address) else { throw APIError(message: "Hyperliquid did not answer.") }
        return state
    }

    private func credit(micros: UInt64, key: SecpKey) async throws {
        let s = try loadSecrets()
        let enc = try ArciumCipher.encrypt([UInt128(s.slotId)!], to: try mxe())
        let message = Self.returnMessage(pool: try Base58.decode(try deployed().pool), micros: micros, encrypted: enc)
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

    /// A network switch: stops polling and reading, and drops every secret and key held in memory.
    /// The Keychain keeps them for the next launch on this network.
    func shutDown() {
        pollTask?.cancel()
        pollTask = nil
        absorbTask?.cancel()
        absorbTask = nil
        secrets = nil
        keys = [:]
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
