import Foundation
import Testing
@testable import Ion

/// Vectors from the Hyperliquid Python SDK, for both networks.
///
/// "SDK test" vectors are transcribed from tests/signing_test.py in hyperliquid-dex/hyperliquid-python-sdk
/// (commit 2fdb18f, 2026-06-04), both columns. "SDK generated" vectors were produced by running that
/// SDK (hyperliquid-python-sdk 0.24.1 from PyPI) on the same throwaway key, for the actions Ion sends
/// that the SDK's tests do not cover: approveAgent, a margin setting change, a reduce-only IOC close
/// and a cancel. Testnet ones are inline; mainnet ones are Vectors/hl-sdk-mainnet.json
/// (scripts/vectors/gen-hl-mainnet.py), and the mainnet user-signed actions with Ion's chain id
/// 0xa4b1 are Vectors/hl-sdk-mainnet-a4b1.json (gen-hl-mainnet-a4b1.py, the SDK's own sign_inner).
/// The generators re-ran the SDK's own usdSend vector first and matched it, so their environment is
/// the vendor's. The SDK's to_hex strips leading zeros from r and s, so parts compare as numbers.
///
/// Every signature here goes through the app's own profiles (HLNetwork.testnet, .mainnet), so a
/// wrong source, chain name or chain id in NetworkProfile fails a vector.
struct HLSignerTests {
    let key: SecpKey
    private let testnet = HLNetwork.testnet
    private let mainnet = HLNetwork.mainnet

    init() throws {
        key = try SecpKey(rawRepresentation: Data(hex: sdkTestKey))
    }

    private func expectSignature(_ sig: EVMSignature, r: String, s: String, v: UInt8, _ what: String) throws {
        #expect(try stripped(sig.r) == stripped(Data(hex: padded(r))), "\(what): r")
        #expect(try stripped(sig.s) == stripped(Data(hex: padded(s))), "\(what): s")
        #expect(sig.v == v, "\(what): v")
        #expect(sig.r.count == 32 && sig.s.count == 32, "\(what): r and s are posted as 32 bytes")
    }

    private func expectSignature(_ sig: EVMSignature, _ vector: Any?, _ what: String) throws {
        let v = try #require(vector as? [String: Any], "\(what): vector missing")
        try expectSignature(sig, r: v["r"] as! String, s: v["s"] as! String, v: UInt8((v["v"] as! NSNumber).intValue), what)
    }

    private func padded(_ hex: String) -> String {
        let body = hex.hasPrefix("0x") ? String(hex.dropFirst(2)) : hex
        return String(repeating: "0", count: max(0, 64 - body.count)) + body
    }

    private func stripped(_ d: Data) -> Data { Data(d.drop { $0 == 0 }) }

    private static let gtcOrder = HLActions.order([.init(asset: 1, isBuy: true, price: 100, size: 100, reduceOnly: false, tif: .gtc)])
    private static let cloidOrder = HLActions.order([.init(asset: 1, isBuy: true, price: 100, size: 100, reduceOnly: false, tif: .gtc, cloid: "0x00000000000000000000000000000001")])
    private static let dummy = MsgValue.object(["type": .string("dummy"), "num": .int(100_000_000_000)])
    private static let vault = "0x1719884eb866cb12b2287399b15f7db5e7d775ea"
    /// The only SDK vector with a nested map inside `t` that is not a limit, so it pins nested key
    /// order (Ion's public disaster stop has this shape).
    private static let tpslOrder = MsgValue.object([
        "type": .string("order"),
        "orders": .array([.object([
            "a": .int(1), "b": .bool(true), "p": .string("100"), "s": .string("100"), "r": .bool(false),
            "t": .object(["trigger": .object(["isMarket": .bool(true), "triggerPx": .string("103"), "tpsl": .string("sl")])]),
        ])]),
        "grouping": .string("na"),
    ])
    private static let createSubAccount = MsgValue.object(["type": .string("createSubAccount"), "name": .string("example")])
    private static let subAccountTransfer = MsgValue.object([
        "type": .string("subAccountTransfer"), "subAccountUser": .string("0x1d9470d4b963f552e6f671a81619d395877bf409"),
        "isDeposit": .bool(true), "usd": .int(10),
    ])
    private static let scheduleCancelNow = MsgValue.object(["type": .string("scheduleCancel")])
    private static let scheduleCancel = MsgValue.object(["type": .string("scheduleCancel"), "time": .int(123_456_789)])

    // SDK test: test_phantom_agent_creation_matches_production
    @Test func productionActionHash() throws {
        let action = HLActions.order([.init(asset: 4, isBuy: true, price: Decimal(string: "1670.1")!, size: Decimal(string: "0.0147")!, reduceOnly: false, tif: .ioc)])
        let hash = try HLSigner.actionHash(action, nonce: 1_677_777_606_040)
        #expect(hash.hex0x == "0x0fcbeda5ae3c4950a548021552a4fea2226858c4453571bf3f24ba017eac2908")
    }

    // MARK: SDK tests, testnet column

    // SDK test: test_l1_action_signing_order_matches, testnet half.
    @Test func testnetGtcOrder() throws {
        let sig = try HLSigner.signL1(Self.gtcOrder, nonce: 0, key: key, venue: testnet)
        try expectSignature(sig, r: "0x82b2ba28e76b3d761093aaded1b1cdad4960b3af30212b343fb2e6cdfa4e3d54", s: "0x6b53878fc99d26047f4d7e8c90eb98955a109f44209163f52d8dc4278cbbd9f5", v: 27, "testnet Gtc")
    }

    // SDK test: test_l1_action_signing_order_with_cloid_matches, testnet half.
    @Test func testnetOrderWithCloid() throws {
        let sig = try HLSigner.signL1(Self.cloidOrder, nonce: 0, key: key, venue: testnet)
        try expectSignature(sig, r: "0xeba0664bed2676fc4e5a743bf89e5c7501aa6d870bdb9446e122c9466c5cd16d", s: "0x7f3e74825c9114bc59086f1eebea2928c190fdfbfde144827cb02b85bbe90988", v: 28, "testnet cloid")
    }

    // SDK test: test_l1_action_signing_matches and _with_vault, testnet halves.
    @Test func testnetDummyWithAndWithoutVault() throws {
        try expectSignature(try HLSigner.signL1(Self.dummy, nonce: 0, key: key, venue: testnet),
            r: "0x542af61ef1f429707e3c76c5293c80d01f74ef853e34b76efffcb57e574f9510", s: "0x17b8b32f086e8cdede991f1e2c529f5dd5297cbe8128500e00cbaf766204a613", v: 28, "testnet dummy")
        try expectSignature(try HLSigner.signL1(Self.dummy, nonce: 0, key: key, venue: testnet, vaultAddress: Self.vault),
            r: "0xe281d2fb5c6e25ca01601f878e4d69c965bb598b88fac58e475dd1f5e56c362b", s: "0x7ddad27e9a238d045c035bc606349d075d5c5cd00a6cd1da23ab5c39d4ef0f60", v: 27, "testnet dummy with vault")
    }

    // SDK test: test_l1_action_signing_tpsl_order_matches, testnet half.
    @Test func testnetTriggerOrder() throws {
        try expectSignature(try HLSigner.signL1(Self.tpslOrder, nonce: 0, key: key, venue: testnet),
            r: "0x971c554d917c44e0e1b6cc45d8f9404f32172a9d3b3566262347d0302896a2e4", s: "0x206257b104788f80450f8e786c329daa589aa0b32ba96948201ae556d5637eac", v: 28, "testnet tpsl")
    }

    // MARK: SDK tests, the whole mainnet column

    /// Every `signature_mainnet` in signing_test.py, signed with the app's mainnet profile.
    @Test func mainnetColumn() throws {
        let column: [(String, MsgValue, String?, String, String, UInt8)] = [
            ("test_l1_action_signing_matches", Self.dummy, nil,
             "0x53749d5b30552aeb2fca34b530185976545bb22d0b3ce6f62e31be961a59298", "0x755c40ba9bf05223521753995abb2f73ab3229be8ec921f350cb447e384d8ed8", 27),
            ("test_l1_action_signing_order_matches", Self.gtcOrder, nil,
             "0xd65369825a9df5d80099e513cce430311d7d26ddf477f5b3a33d2806b100d78e", "0x2b54116ff64054968aa237c20ca9ff68000f977c93289157748a3162b6ea940e", 28),
            ("test_l1_action_signing_order_with_cloid_matches", Self.cloidOrder, nil,
             "0x41ae18e8239a56cacbc5dad94d45d0b747e5da11ad564077fcac71277a946e3", "0x3c61f667e747404fe7eea8f90ab0e76cc12ce60270438b2058324681a00116da", 27),
            ("test_l1_action_signing_matches_with_vault", Self.dummy, Self.vault,
             "0x3c548db75e479f8012acf3000ca3a6b05606bc2ec0c29c50c515066a326239", "0x4d402be7396ce74fbba3795769cda45aec00dc3125a984f2a9f23177b190da2c", 28),
            ("test_l1_action_signing_tpsl_order_matches", Self.tpslOrder, nil,
             "0x98343f2b5ae8e26bb2587daad3863bc70d8792b09af1841b6fdd530a2065a3f9", "0x6b5bb6bb0633b710aa22b721dd9dee6d083646a5f8e581a20b545be6c1feb405", 27),
            ("test_create_sub_account_action", Self.createSubAccount, nil,
             "0x51096fe3239421d16b671e192f574ae24ae14329099b6db28e479b86cdd6caa7", "0xb71f7d293af92d3772572afb8b102d167a7cef7473388286bc01f52a5c5b423", 27),
            ("test_sub_account_transfer_action", Self.subAccountTransfer, nil,
             "0x43592d7c6c7d816ece2e206f174be61249d651944932b13343f4d13f306ae602", "0x71a926cb5c9a7c01c3359ec4c4c34c16ff8107d610994d4de0e6430e5cc0f4c9", 28),
            ("test_schedule_cancel_action, no time", Self.scheduleCancelNow, nil,
             "0x6cdfb286702f5917e76cd9b3b8bf678fcc49aec194c02a73e6d4f16891195df9", "0x6557ac307fa05d25b8d61f21fb8a938e703b3d9bf575f6717ba21ec61261b2a0", 27),
            ("test_schedule_cancel_action, time 123456789", Self.scheduleCancel, nil,
             "0x609cb20c737945d070716dcc696ba030e9976fcf5edad87afa7d877493109d55", "0x16c685d63b5c7a04512d73f183b3d7a00da5406ff1f8aad33f8ae2163bab758b", 28),
        ]
        #expect(column.count == 9, "every signature_mainnet in signing_test.py")
        for (name, action, vault, r, s, v) in column {
            try expectSignature(try HLSigner.signL1(action, nonce: 0, key: key, venue: mainnet, vaultAddress: vault), r: r, s: s, v: v, name)
        }
    }

    /// The source is the only L1 difference between the networks, and it changes the digest.
    @Test func l1DigestsDifferOnlyBySource() throws {
        #expect(try HLSigner.l1Digest(Self.gtcOrder, nonce: 0, source: mainnet.source) != HLSigner.l1Digest(Self.gtcOrder, nonce: 0, source: testnet.source))
        #expect(HLSigner.exchangeDomain.chainId == 1337, "L1 actions use chain id 1337 on both networks")
    }

    // MARK: SDK generated, testnet
    @Test func testnetUpdateLeverage() throws {
        let action = Self.leverageTen
        #expect(try HLSigner.actionHash(action, nonce: 1_700_000_000_123).hex0x == "0x2781ed4608d91c2ff1855063d2ee7824ddbe4efb2c232fafa2e06b462a65d717")
        try expectSignature(try HLSigner.signL1(action, nonce: 1_700_000_000_123, key: key, venue: testnet),
            r: "0x90b66089631b98b912361304244b4522a5eaea6040a7b805583a0b95f45dbd98", s: "0x32301e1de63ed8378ae5e4e7e9ff4a6b9ffe863d37d7119dd87c501a445357e0", v: 27, "updateLeverage")
    }

    private static let leverageTen = HLActions.updateLeverage(asset: 3, isCross: true, leverage: 10)

    // MARK: SDK generated, mainnet (Vectors/hl-sdk-mainnet.json)

    @Test func mainnetActionsIonSends() throws {
        let v = try VectorFiles.json("hl-sdk-mainnet")
        #expect(key.address == (v["key_address"] as? String), "the vectors' key")
        let cases: [(String, MsgValue, Int64)] = [
            ("mainnet_btc_ioc_close", HLActions.order([.init(asset: 0, isBuy: false, price: 85500, size: Decimal(string: "0.00123")!, reduceOnly: true, tif: .ioc)]), 1_733_000_000_000),
            ("mainnet_ioc_close_asset3", HLActions.order([.init(asset: 3, isBuy: false, price: 91234, size: Decimal(string: "0.00123")!, reduceOnly: true, tif: .ioc)]), 1_733_000_000_000),
            ("mainnet_cancel", HLActions.cancel(asset: 3, oid: 123_456_789), 1_733_000_000_001),
            ("mainnet_update_leverage", Self.leverageTen, 1_700_000_000_123),
        ]
        for (name, action, nonce) in cases {
            let vector = try #require(v[name] as? [String: Any], "\(name) missing")
            #expect((vector["nonce"] as? NSNumber)?.int64Value == nonce, "\(name): nonce")
            #expect(try HLSigner.actionHash(action, nonce: nonce).hex0x == vector["hash"] as? String, "\(name): action hash")
            try expectSignature(try HLSigner.signL1(action, nonce: nonce, key: key, venue: mainnet), vector["sig"], name)
        }
    }

    @Test func testnetReduceOnlyIocClose() throws {
        let action = HLActions.order([.init(asset: 3, isBuy: false, price: 91234, size: Decimal(string: "0.00123")!, reduceOnly: true, tif: .ioc)])
        #expect(try HLSigner.actionHash(action, nonce: 1_733_000_000_000).hex0x == "0xbd0a5c7298a6321b77ecb76f3ea4567ca99504b63063baceeddd1906b9f8eca7")
        try expectSignature(try HLSigner.signL1(action, nonce: 1_733_000_000_000, key: key, venue: testnet),
            r: "0x58d2af243c13531c615caa22c59aa5f374a964210c7a5aa0a47d6b71e327bf50", s: "0x51727d452ee25bd46dd3a6653be617eda0cfd810871d45a283f00cea59864abc", v: 27, "IOC close")
    }

    @Test func testnetCancel() throws {
        try expectSignature(try HLSigner.signL1(HLActions.cancel(asset: 3, oid: 123_456_789), nonce: 1_733_000_000_001, key: key, venue: testnet),
            r: "0x788d04e6b1cea307e665cbccf95cfa99ebdf1fc696303d5f14509d025bc87935", s: "0x782db179a03139fac10d2fb0fa599016f6d466a8bd54add408ef87658a891cbd", v: 27, "cancel")
    }

    @Test func testnetApproveAgent() throws {
        let agent = "0x5e9ee1089755c3435139848e47e6635505d5a13a"
        try expectSignature(try HLSigner.signApproveAgent(agentAddress: agent, agentName: "ion", nonce: 1_700_000_000_000, vaultKey: key, venue: testnet),
            r: "0xf0bf88fc2f8739d37571ccbdcd7056d69d5c7215f8bf2981cc5f42745f919f9f", s: "0x7b44989e2f08d0f5caefbbb30b44aef54db93229e0c79946a0db4ebd85ce80e0", v: 28, "approveAgent named")
        try expectSignature(try HLSigner.signApproveAgent(agentAddress: agent, agentName: "", nonce: 1_700_000_000_000, vaultKey: key, venue: testnet),
            r: "0x524862e2b34223c4eb528fc24097be7cfc62eae3341856ee0eb2146948511ad6", s: "0x5fe72cee4d895e2632e457f9b42ee7688b3737950e188cd6a936713b992cf109", v: 28, "approveAgent empty name")
    }

    @Test func approveAgentAddressCaseDoesNotChangeTheSignature() throws {
        for venue in [testnet, mainnet] {
            let lower = try HLSigner.approveAgentDigest(agentAddress: "0x5e9ee1089755c3435139848e47e6635505d5a13a", agentName: "ion", nonce: 1, venue: venue)
            let mixed = try HLSigner.approveAgentDigest(agentAddress: "0x5E9EE1089755C3435139848E47E6635505D5A13A", agentName: "ion", nonce: 1, venue: venue)
            #expect(lower == mixed)
        }
    }

    // SDK test: test_sign_usd_transfer_action (testnet). Same user-signed path as approveAgent with a
    // different type table, so it proves the domain and the struct hashing against a vector the
    // vendor wrote by hand rather than one generated for Ion.
    @Test func testnetUsdSendUserSignedVector() throws {
        let digest = HLSigner.usdSendDigest(destination: "0x5e9ee1089755c3435139848e47e6635505d5a13a", amount: "1", time: 1_687_816_341_423, venue: testnet)
        try expectSignature(try key.sign(digest: digest),
            r: "0x637b37dd731507cdd24f46532ca8ba6eec616952c56218baeff04144e4a77073", s: "0x11a6a24900e6e314136d2592e2f8d502cd89b7c15b198e1bee043c9589f9fad7", v: 27, "usdSend")
    }

    @Test func nonceAboveTwoToThe32IsNotTruncated() throws {
        let a = try HLSigner.actionHash(Self.gtcOrder, nonce: 1_700_000_000_000)
        let b = try HLSigner.actionHash(Self.gtcOrder, nonce: 1_700_000_000_000 + (1 << 32))
        #expect(a != b)
    }

    /// The SDK's own user-signed path keeps signatureChainId 0x66eee on mainnet; only
    /// hyperliquidChain says Mainnet. Ion's code reproduces it when given that chain id.
    @Test func mainnetUserSignedWithTheSDKsChainId() throws {
        let v = try VectorFiles.json("hl-sdk-mainnet")
        let sdkPath = HLNetwork(api: mainnet.api, app: mainnet.app, source: mainnet.source, chain: "Mainnet", signatureChainId: 0x66eee)
        let agent = "0x5e9ee1089755c3435139848e47e6635505d5a13a"
        for (name, agentName) in [("mainnet_approve_agent_named", "ion"), ("mainnet_approve_agent_empty", "")] {
            let vector = try #require(v[name] as? [String: Any])
            let action = try #require(vector["action"] as? [String: Any])
            #expect(action["hyperliquidChain"] as? String == "Mainnet" && action["signatureChainId"] as? String == "0x66eee")
            try expectSignature(try HLSigner.signApproveAgent(agentAddress: agent, agentName: agentName, nonce: 1_700_000_000_000, vaultKey: key, venue: sdkPath),
                                vector["sig"], name)
        }
        let send = try #require(v["mainnet_usd_send"] as? [String: Any])
        try expectSignature(try key.sign(digest: HLSigner.usdSendDigest(destination: agent, amount: "1", time: 1_687_816_341_423, venue: sdkPath)),
                            send["sig"], "mainnet usdSend 0x66eee")
    }

    /// What Ion signs on mainnet: hyperliquidChain Mainnet with networks.json's 0xa4b1, as the SDK's
    /// sign_inner computes it (Vectors/hl-sdk-mainnet-a4b1.json).
    @Test func mainnetUserSignedWithIonsChainId() throws {
        let v = try VectorFiles.json("hl-sdk-mainnet-a4b1")
        #expect(mainnet.signatureChainId == 0xa4b1 && mainnet.signatureChainIdHex == "0xa4b1" && mainnet.chain == "Mainnet")
        let agent = "0x5e9ee1089755c3435139848e47e6635505d5a13a"
        try expectSignature(try HLSigner.signApproveAgent(agentAddress: agent, agentName: "ion", nonce: 1_700_000_000_000, vaultKey: key, venue: mainnet),
                            v["approve_agent_ion"], "mainnet approveAgent named, 0xa4b1")
        try expectSignature(try HLSigner.signApproveAgent(agentAddress: agent, agentName: "", nonce: 1_700_000_000_000, vaultKey: key, venue: mainnet),
                            v["approve_agent_empty"], "mainnet approveAgent empty, 0xa4b1")
        try expectSignature(try key.sign(digest: HLSigner.usdSendDigest(destination: agent, amount: "1", time: 1_687_816_341_423, venue: mainnet)),
                            v["usd_send"], "mainnet usdSend, 0xa4b1")
    }

    /// The posted half carries exactly the values the signed half used, on both networks.
    @Test func userSignedPayloadsCarryTheSignedValues() {
        for (venue, chain, id) in [(testnet, "Testnet", "0x66eee"), (mainnet, "Mainnet", "0xa4b1")] {
            let action = HLActions.approveAgent(agentAddress: "0xABCDEF0000000000000000000000000000000001", agentName: "ion", nonce: 42, venue: venue)
            #expect(action["hyperliquidChain"] == .string(chain))
            #expect(action["signatureChainId"] == .string(id))
            #expect(action["agentAddress"] == .string("0xabcdef0000000000000000000000000000000001"))
            #expect(action["nonce"] == .int(42))
            let send = HLActions.usdSend(destination: "0xABCDEF0000000000000000000000000000000001", amount: "1", time: 7, venue: venue)
            #expect(send["hyperliquidChain"] == .string(chain) && send["signatureChainId"] == .string(id))
            #expect(HLSigner.userSignedDomain(venue).chainId == UInt64(id.dropFirst(2), radix: 16))
        }
    }
}
