import Foundation
import Testing
@testable import Ion

/// The key stores, run in the simulator's keychain. The simulator has no Secure Enclave, so this
/// covers the ECIES wrap, the overwrite guard and tamper detection, not the enclave's access control.
@Suite(.serialized)
struct VaultKeyStoreTests {
    init() { VaultKeyStore.deleteAll() }

    @Test func createThenUnwrapGivesTheSameKey() async throws {
        defer { VaultKeyStore.deleteAll() }
        let address = try VaultKeyStore.create()
        #expect(VaultKeyStore.address == address)
        let unwrapped = try await VaultKeyStore.withVaultKey(reason: "test") { $0.address }
        #expect(unwrapped == address)
    }

    @Test func refusesToOverwriteAnExistingVault() throws {
        defer { VaultKeyStore.deleteAll() }
        let first = try VaultKeyStore.create()
        #expect(throws: VaultError.self) { try VaultKeyStore.create() }
        #expect(VaultKeyStore.address == first)
    }

    @Test func aSwappedAddressFailsTheSeal() async throws {
        defer { VaultKeyStore.deleteAll() }
        _ = try VaultKeyStore.create()
        // The address is the AES-GCM associated data: pointing the vault at another account breaks it.
        try Keychain.set(Data("0x0000000000000000000000000000000000000001".utf8), account: "vault.address")
        await #expect(throws: (any Error).self) {
            try await VaultKeyStore.withVaultKey(reason: "test") { $0.address }
        }
    }
}

@Suite(.serialized)
struct FastKeyStoreTests {
    @Test func storeReplacesAndClearsApproval() throws {
        defer { FastKeyStore.deleteAll() }
        let first = try FastKeyStore.createFresh()
        FastKeyStore.isApproved = true
        #expect(FastKeyStore.isApproved)
        let next = try SecpKey.generate()
        try FastKeyStore.store(next)
        #expect(FastKeyStore.address == next.address)
        #expect(FastKeyStore.address != first.address)
        #expect(!FastKeyStore.isApproved, "a new key starts unapproved")
    }

    @Test func readReturnsTheStoredKey() throws {
        defer { FastKeyStore.deleteAll() }
        let key = try FastKeyStore.createFresh()
        #expect(try FastKeyStore.read(context: nil).address == key.address)
    }
}

/// Venue answers into outcomes. A rejection read as a fill would be the worst bug on the screen.
struct HLParseTests {
    private func json(_ s: String) -> Any { try! JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed]) }

    @Test func filledRestingAndPerOrderError() {
        #expect(HLParse.exchange(json(#"{"status":"ok","response":{"type":"order","data":{"statuses":[{"filled":{"totalSz":"0.02","avgPx":"1891.4","oid":77738308}}]}}}"#))
            == .filled(size: "0.02", avgPx: "1891.4", oid: 77_738_308))
        #expect(HLParse.exchange(json(#"{"status":"ok","response":{"type":"order","data":{"statuses":[{"resting":{"oid":77738309}}]}}}"#))
            == .resting(oid: 77_738_309))
        #expect(HLParse.exchange(json(#"{"status":"ok","response":{"type":"order","data":{"statuses":[{"error":"Order must have minimum value of $10."}]}}}"#))
            == .rejected("Order must have minimum value of $10."))
    }

    @Test func topLevelErrorAndNonOrderActions() {
        #expect(HLParse.exchange(json(#"{"status":"err","response":"User or API Wallet 0xabc does not exist."}"#))
            == .rejected("User or API Wallet 0xabc does not exist."))
        #expect(HLParse.exchange(json(#"{"status":"ok","response":{"type":"default"}}"#)) == .accepted)
        #expect(HLParse.exchange(json(#"{"status":"ok","response":{"type":"cancel","data":{"statuses":["success"]}}}"#)) == .accepted)
        #expect(HLParse.exchange(json(#"{"status":"ok","response":{"type":"cancel","data":{"statuses":[{"error":"Order was never placed"}]}}}"#))
            == .rejected("Order was never placed"))
        #expect(HLParse.exchange(json(#""rate limited""#)) == .rejected("rate limited"))
    }

    @Test func clearinghouseSkipsFlatPositions() throws {
        let state = json(#"{"marginSummary":{"accountValue":"412.18","totalMarginUsed":"28.7"},"withdrawable":"380.3","assetPositions":[{"type":"oneWay","position":{"coin":"ETH","szi":"-0.5","entryPx":"1500.1","positionValue":"750","unrealizedPnl":"-3.2","liquidationPx":null,"leverage":{"type":"isolated","value":5}}},{"type":"oneWay","position":{"coin":"BTC","szi":"0.0","entryPx":"1","positionValue":"0","unrealizedPnl":"0","leverage":{"type":"cross","value":20}}}]}"#)
        let (summary, positions) = try #require(HLParse.clearinghouse(state))
        #expect(summary.accountValue == Decimal(string: "412.18"))
        #expect(positions.count == 1)
        #expect(positions[0].coin == "ETH" && !positions[0].isLong && !positions[0].isCross && positions[0].leverage == 5)
        #expect(positions[0].liquidationPx == nil)
    }

    @Test func percentileIsNearestRank() {
        let values = Array(1...20)
        #expect(Stats.percentile(values, 0.5) == 10)
        #expect(Stats.percentile(values, 0.95) == 19)
        #expect(Stats.percentile([], 0.5) == nil)
    }
}
