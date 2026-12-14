import Foundation
import Testing
@testable import Ion

/// Security review findings C2, I3, I6 and I7 (docs/security-review.md), against vectors built by
/// shield/relayer's own code (ios/bridge/vectors.ts) where a message is involved.
struct SlotOwnershipTests {
    let v: [String: Any]
    let owner: Data
    let slotId: UInt128
    /// The vectors come from the devnet relayer, so they pin the testnet deployment.
    let shield = NetworkProfile.testnet.shield.live!

    init() throws {
        v = try VectorFiles.json("shield-tx")
        owner = try Data(hex: v["owner"] as! String)
        slotId = UInt128(v["slot_id"] as! String)!
    }

    private func openSlotExpectation() throws -> ShieldTxExpectation {
        let o = v["open_slot"] as! [String: Any]
        return try ShieldModel.openSlotExpectation(owner: owner, slotId: slotId, viewPub: try Data(hex: o["view_pub"] as! String),
                                                   nonce: UInt128(o["nonce"] as! String)!, zero: try Data(hex: o["zero_ct"] as! String),
                                                   cursor: UInt32(o["cursor"] as! Int), in: shield)
    }

    @Test func pinsMatchTheRelayersAddresses() throws {
        #expect(try ShieldModel.slotAddress(slotId, in: shield) == (try Data(hex: v["slot"] as! String)))
        #expect(try Base58.decode(shield.pool) == (try Data(hex: v["pool"] as! String)))
    }

    @Test func signsItsOwnOpenSlot() throws {
        let raw = try Data(hex: (v["open_slot"] as! [String: Any])["message"] as! String)
        try ShieldTxCheck.verify(raw, signer: owner, expect: try openSlotExpectation())
    }

    /// C2: the bridge puts its own key in the owner position and the phone's key in as an idle signer.
    @Test func refusesAnOpenSlotTheBridgeWouldOwn() throws {
        let raw = try Data(hex: v["open_slot_owned_by_bridge"] as! String)
        let pinned = try openSlotExpectation()
        // The check before the fix (data bytes only) signs it: that is the finding.
        try ShieldTxCheck.verify(raw, signer: owner, expect: ShieldTxExpectation(discriminator: pinned.discriminator, dataLength: pinned.dataLength, fixed: pinned.fixed))
        #expect(throws: ShieldTxCheck.Refused.self) { try ShieldTxCheck.verify(raw, signer: owner, expect: pinned) }
    }

    @Test func refusesAFundingFromASlotTheBridgeOwns() throws {
        let f = v["fund_request"] as! [String: Any]
        let expect = try ShieldModel.fundExpectation(owner: owner, slotId: slotId, size: UInt64(f["size"] as! String)!,
                                                     destination: try Data(hex: f["destination"] as! String), in: shield)
        try ShieldTxCheck.verify(try Data(hex: f["message"] as! String), signer: owner, expect: expect)
        #expect(throws: ShieldTxCheck.Refused.self) {
            try ShieldTxCheck.verify(try Data(hex: v["fund_request_owned_by_bridge"] as! String), signer: owner, expect: expect)
        }
    }

    private func slotAccount(owner: Data, viewKey: Data, pool: Data, slotId: UInt128) -> Data {
        var d = ShieldModel.SlotAccount.discriminator
        d.append(pool)
        d.append(Borsh.u128(slotId))
        d.append(owner)
        d.append(viewKey)
        d.append(Borsh.u128(77))
        d.append(Data(repeating: 0xcc, count: 32))
        d.append(Borsh.u32(5))
        d.append(Data(repeating: 0, count: 191 - d.count))
        return d
    }

    @Test func slotOnChainMustCarryThisPhonesOwnerAndViewKey() throws {
        let pool = try Base58.decode(shield.pool)
        let view = Data(repeating: 0x22, count: 32)
        let mine = try ShieldModel.SlotAccount.parse(slotAccount(owner: owner, viewKey: view, pool: pool, slotId: slotId))
        #expect(mine.cursor == 5 && mine.nonce == 77 && mine.balanceCt == Data(repeating: 0xcc, count: 32))
        #expect(mine.belongs(pool: pool, slotId: slotId, owner: owner, viewKey: view))
        let theirs = try ShieldModel.SlotAccount.parse(slotAccount(owner: Data(repeating: 0x33, count: 32), viewKey: view, pool: pool, slotId: slotId))
        #expect(!theirs.belongs(pool: pool, slotId: slotId, owner: owner, viewKey: view))
        let otherView = try ShieldModel.SlotAccount.parse(slotAccount(owner: owner, viewKey: Data(repeating: 0x44, count: 32), pool: pool, slotId: slotId))
        #expect(!otherView.belongs(pool: pool, slotId: slotId, owner: owner, viewKey: view))
        var garbled = slotAccount(owner: owner, viewKey: view, pool: pool, slotId: slotId)
        garbled[0] ^= 1
        #expect(throws: APIError.self) { try ShieldModel.SlotAccount.parse(garbled) }
    }
}

/// I3: a fire counts only for the stop instance this phone sealed.
struct StopIdentityTests {
    private func account(status: UInt8, masterNonce: UInt128) -> Data {
        var d = Data(count: 391)
        d[IonConfig.Stops.stopStatusOffset] = status
        d.replaceSubrange(26..<42, with: Borsh.u128(masterNonce))
        return d
    }

    @Test func chainFireCountsOnlyTheSealedInstance() {
        let sealed = account(status: IonConfig.Stops.statusFired, masterNonce: 18_446_744_073_709_551_621)
        #expect(StopsModel.chainFire(sealed, expected: "18446744073709551621") == .fired)
        // retire_stop then add_stop under the same id: the program's counter gives a new master_nonce.
        let recreated = account(status: IonConfig.Stops.statusFired, masterNonce: 18_446_744_073_709_551_683)
        #expect(StopsModel.chainFire(recreated, expected: "18446744073709551621") == .replaced)
        #expect(StopsModel.chainFire(account(status: IonConfig.Stops.statusLive, masterNonce: 18_446_744_073_709_551_621), expected: "18446744073709551621") == .notFired)
        #expect(StopsModel.chainFire(nil, expected: "18446744073709551621") == .notFired)
        // A stop recorded before this check has no nonce: the chain alone never closes its position.
        #expect(StopsModel.chainFire(sealed, expected: nil) == .notFired)
    }

    @Test func masterNonceIsReadAtTheProgramsOffset() {
        // program/programs/ion/src/lib.rs layout test: master_nonce 0x0405...1213 at STOP_MASTER_NONCE (26).
        let value: UInt128 = 0x0405_0607_0809_0a0b_0c0d_0e0f_1011_1213
        #expect(StopsModel.masterNonce(account(status: 0, masterNonce: value)) == value)
        #expect(IonConfig.Stops.stopMasterNonceOffset == 26)
    }
}

/// I6: stop decisions use only fresh marks, and every watched coin keeps its feed.
struct FreshMarkTests {
    @Test func oldMarksAreRefused() {
        let now = Date()
        #expect(AppModel.fresh(3_000, at: now.addingTimeInterval(-3), now: now) == 3_000)
        #expect(AppModel.fresh(3_000, at: now.addingTimeInterval(-(AppModel.markMaxAge + 1)), now: now) == nil)
        #expect(AppModel.fresh(3_000, at: nil, now: now) == nil)
        #expect(AppModel.fresh(nil, at: now, now: now) == nil)
    }

    @Test func subscriptionsFollowTheWatchedCoins() {
        let up = HLSocket.subscriptionChanges(from: ["BTC"], to: ["BTC", "ETH", "SOL"])
        #expect(up.add == ["ETH", "SOL"] && up.remove.isEmpty)
        let down = HLSocket.subscriptionChanges(from: ["BTC", "ETH"], to: ["ETH"])
        #expect(down.add.isEmpty && down.remove == ["BTC"])
    }

    @MainActor @Test func aCoinWithAStopStaysWatchedWhenOffScreen() async throws {
        let app = AppModel()
        app.watchMarks(["BTC"], as: "screen")
        app.watchMarks(["ETH"], as: "stops")
        app.watchMarks(["ETH", "SOL"], as: "positions")
        #expect(app.watchedCoins == ["BTC", "ETH", "SOL"])
        app.watchMarks([], as: "positions")
        #expect(app.watchedCoins == ["BTC", "ETH"])
    }
}

/// I7: the app never asks the Shield bridge for the slot or the deposit wallet.
struct ShieldReadsTests {
    @Test func noSlotOrWalletReadThroughTheBridge() throws {
        let iosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let api = try String(contentsOf: iosDir.appending(path: "Ion/Network/IonAPI.swift"), encoding: .utf8)
        #expect(!api.contains("\"slot/"))
        #expect(!api.contains("\"wallet/"))
        let bridge = try String(contentsOf: iosDir.appending(path: "bridge/shield-bridge.ts"), encoding: .utf8)
        #expect(!bridge.contains("GET /slot"))
        #expect(!bridge.contains("GET /wallet"))
    }
}
