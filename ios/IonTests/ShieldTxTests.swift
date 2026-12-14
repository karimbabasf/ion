import Foundation
import Testing
@testable import Ion

/// The phone's check of Shield transactions it is asked to sign, and its return signature, against
/// messages built by shield/relayer's own code (ios/bridge/vectors.ts writes shield-tx.json).
struct ShieldTxTests {
    let v: [String: Any]
    let owner: Data

    init() throws {
        v = try VectorFiles.json("shield-tx")
        owner = try Data(hex: v["owner"] as! String)
    }

    private func section(_ name: String) -> [String: Any] { v[name] as! [String: Any] }

    private func fundExpectation(size: UInt64, destination: String) throws -> ShieldTxExpectation {
        ShieldTxExpectation(discriminator: [145, 125, 75, 220, 106, 114, 246, 19], dataLength: 52,
                            fixed: [(16, Borsh.u64(size)), (24, try Data(hex: destination))])
    }

    @Test func parsesAV0MessageWithALookupTable() throws {
        let msg = try SolanaMessage(try Data(hex: section("fund_request")["message"] as! String))
        #expect(msg.requiredSignatures == 2)
        #expect(msg.staticKeys[0] == (try Data(hex: v["payer"] as! String)))
        #expect(msg.staticKeys[1] == owner)
        #expect(msg.instructions.count == 2)
    }

    @Test func signsTheFundingItAskedFor() throws {
        let s = section("fund_request")
        let raw = try Data(hex: s["message"] as! String)
        try ShieldTxCheck.verify(raw, signer: owner, expect: try fundExpectation(size: UInt64(s["size"] as! String)!, destination: s["destination"] as! String))
    }

    @Test func refusesAnotherSizeOrDestination() throws {
        let s = section("fund_request")
        let raw = try Data(hex: s["message"] as! String)
        #expect(throws: ShieldTxCheck.Refused.self) {
            try ShieldTxCheck.verify(raw, signer: owner, expect: try fundExpectation(size: 1_000_000_000, destination: s["destination"] as! String))
        }
        #expect(throws: ShieldTxCheck.Refused.self) {
            try ShieldTxCheck.verify(raw, signer: owner, expect: try fundExpectation(size: 100_000_000, destination: "0x" + String(repeating: "11", count: 20)))
        }
    }

    @Test func refusesAnExtraInstructionThatSpendsTheOwnersKey() throws {
        let raw = try Data(hex: v["fund_request_with_transfer"] as! String)
        let s = section("fund_request")
        #expect(throws: ShieldTxCheck.Refused.self) {
            try ShieldTxCheck.verify(raw, signer: owner, expect: try fundExpectation(size: UInt64(s["size"] as! String)!, destination: s["destination"] as! String))
        }
    }

    @Test func refusesToBeTheFeePayer() throws {
        let s = section("fund_request")
        let raw = try Data(hex: s["message"] as! String)
        #expect(throws: ShieldTxCheck.Refused.self) {
            try ShieldTxCheck.verify(raw, signer: try Data(hex: v["payer"] as! String),
                                     expect: try fundExpectation(size: UInt64(s["size"] as! String)!, destination: s["destination"] as! String))
        }
    }

    @Test func withdrawMustPayThePhonesOwnAddress() throws {
        // The phone derives the recipient's token account itself and requires it in the instruction.
        let recipientOwner = try Data(hex: v["recipient_owner"] as! String)
        let ata = try SolanaPDA.find(seeds: [recipientOwner, try Base58.decode(IonConfig.Solana.tokenProgram), try Base58.decode(NetworkProfile.testnet.shield.mint)],
                                     programId: try Base58.decode(IonConfig.Solana.associatedTokenProgram)).address
        #expect(ata == (try Data(hex: v["recipient_ata"] as! String)))
        let s = section("withdraw")
        let amount = UInt64(s["amount"] as! String)!
        let expect = ShieldTxExpectation(discriminator: [183, 18, 70, 156, 148, 109, 161, 34], dataLength: 24,
                                         fixed: [(16, Borsh.u64(amount))], accounts: [(5, ata)])
        try ShieldTxCheck.verify(try Data(hex: s["message"] as! String), signer: owner, expect: expect)
        #expect(throws: ShieldTxCheck.Refused.self) {
            try ShieldTxCheck.verify(try Data(hex: v["withdraw_elsewhere"] as! String), signer: owner, expect: expect)
        }
    }

    @Test func returnMessageAndSignatureMatchTheRelayer() throws {
        let c = section("close_credit")
        let enc = ArciumCiphertext(publicKey: try Data(hex: c["pubkey"] as! String), nonce: UInt128(c["nonce"] as! String)!,
                                   ciphertexts: [try Data(hex: c["ct"] as! String)])
        let message = ShieldModel.returnMessage(pool: try Data(hex: c["pool"] as! String), micros: UInt64(c["amount"] as! String)!, encrypted: enc)
        #expect(message.hexString == c["message"] as! String)
        let key = try SecpKey(rawRepresentation: try Data(hex: c["funded_key"] as! String))
        #expect(key.address == c["funded_address"] as! String)
        let sig = try key.sign(digest: Keccak256.hash(message))
        #expect((sig.r + sig.s).hexString == c["signature"] as! String)
        #expect(Int(sig.v) - 27 == c["recovery_id"] as! Int)
    }

    @Test func relayerEventsParse() {
        if case .heartbeat(let ids, let key)? = RelayerAPI.parse("hb", ["stops": ["ab", "cd"], "x25519": "c0d5"]) {
            #expect(ids == ["ab", "cd"] && key == "c0d5")
        } else { Issue.record("hb did not parse") }
        if case .backstopFired(let ids)? = RelayerAPI.parse("backstop_fired", ["ids": ["ab"]]) { #expect(ids == ["ab"]) } else { Issue.record("backstop_fired") }
        #expect(RelayerAPI.parse("chain", [:]) == nil)
    }

    @Test func hiddenStopSidesAndUnits() {
        let base = HiddenStop(id: "00", account: "main", coin: "BTC", positionIsLong: true, kind: .stopLoss, trigger: 1, size: 1,
                              cancelKey: "1", phase: .sealing, note: nil, disasterOid: nil, createdAt: .now)
        #expect(base.above == false)
        var tp = base
        tp = HiddenStop(id: "00", account: "main", coin: "BTC", positionIsLong: false, kind: .stopLoss, trigger: 1, size: 1,
                        cancelKey: "1", phase: .sealing, note: nil, disasterOid: nil, createdAt: .now)
        #expect(tp.above == true)
        #expect(StopsModel.e8(Decimal(string: "91234.5")!) == 9_123_450_000_000)
        #expect(StopsModel.e8(Decimal(string: "0.00012")!) == 12_000)
    }

    /// A relayer's "backstop fired" only closes a position once Hyperliquid's price is past the trigger.
    @Test func backstopNeedsThePriceAtTheTrigger() {
        let longStop = HiddenStop(id: "00", account: "main", coin: "BTC", positionIsLong: true, kind: .stopLoss, trigger: 90_000, size: 1,
                                  cancelKey: "1", phase: .live, note: nil, disasterOid: nil, createdAt: .now)
        #expect(!StopsModel.crossed(longStop, mark: 90_001))
        #expect(StopsModel.crossed(longStop, mark: 90_000))
        #expect(StopsModel.crossed(longStop, mark: 89_000))
        let shortStop = HiddenStop(id: "00", account: "main", coin: "BTC", positionIsLong: false, kind: .stopLoss, trigger: 90_000, size: 1,
                                   cancelKey: "1", phase: .live, note: nil, disasterOid: nil, createdAt: .now)
        #expect(!StopsModel.crossed(shortStop, mark: 89_999))
        #expect(StopsModel.crossed(shortStop, mark: 90_500))
    }

    /// The public safety stop sits beyond the hidden trigger, never between it and the mark.
    @Test func safetyStopSitsBeyondTheTrigger() {
        #expect(StopsModel.disasterTrigger(trigger: 90_000, isLong: true, distance: 0.03) == 87_300)
        #expect(StopsModel.disasterTrigger(trigger: 90_000, isLong: false, distance: 0.03) == 92_700)
    }

    /// The public disaster stop's wire form: hash from the G2 relayer's TypeScript client
    /// (relayer/src/hl/actions.ts on branch g2-relayer) for the same order and nonce.
    @Test func disasterStopTriggerOrderHashMatchesTheRelayerClient() throws {
        let order = HLActions.Order(asset: 3, isBuy: false, price: 81_000, size: Decimal(string: "0.00015")!, reduceOnly: true, tif: .gtc,
                                    trigger: .init(triggerPx: 89_000, isMarket: true, tpsl: "sl"))
        let hash = try HLSigner.actionHash(HLActions.order([order]), nonce: 1_797_000_000_000)
        #expect(hash.hex0x == "0xa41e6610d905e3811e7951f621c909b3435b7e76911c1de7ec777dabbd2bdc51")
    }
}
