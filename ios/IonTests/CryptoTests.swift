import Foundation
import Testing
@testable import Ion

/// The key the Hyperliquid Python SDK's own signing tests use. It holds nothing on any network.
let sdkTestKey = "0x0123456789012345678901234567890123456789012345678901234567890123"

struct KeccakTests {
    @Test func emptyInput() {
        #expect(Keccak256.hash(Data()).hexString == "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470")
    }

    @Test func abc() {
        #expect(Keccak256.hash(Data("abc".utf8)).hexString == "4e03657aea45a94fc7d47ba826c8d667c0d1e6e33a64a036ec44f58fa12d6c45")
    }

    @Test func inputsAroundTheRateBoundary() {
        // 135, 136 and 137 bytes: the padding byte lands last, spills a block, or starts a new one.
        let expected = [
            135: "34367dc248bbd832f4e3e69dfaac2f92638bd0bbd18f2912ba4ef454919cf446",
            136: "a6c4d403279fe3e0af03729caada8374b5ca54d8065329a3ebcaeb4b60aa386e",
            137: "d869f639c7046b4929fc92a4d988a8b22c55fbadb802c0c66ebcd484f1915f39",
        ]
        for (length, hex) in expected {
            #expect(Keccak256.hash(Data(repeating: 0x61, count: length)).hexString == hex, "length \(length)")
        }
    }
}

struct SecpKeyTests {
    @Test func addressFromTheSDKKey() throws {
        let key = try SecpKey(rawRepresentation: Data(hex: sdkTestKey))
        #expect(key.address == "0x14791697260e4c9a71f18484c9f997b308e59325")
    }

    @Test func generatedKeysAreDistinctAndRoundTrip() throws {
        let a = try SecpKey.generate()
        let b = try SecpKey.generate()
        #expect(a.address != b.address)
        #expect(try SecpKey(rawRepresentation: a.rawRepresentation).address == a.address)
    }

    @Test func rejectsZeroAndShortKeys() {
        #expect(throws: SecpKeyError.self) { try SecpKey(rawRepresentation: Data(count: 32)) }
        #expect(throws: SecpKeyError.self) { try SecpKey(rawRepresentation: Data(count: 31)) }
    }
}

struct MsgPackTests {
    // Expected bytes are Python msgpack.packb output (msgpack 1.x, the version the SDK pins).
    @Test func integersUseTheShortestForm() {
        let ints: [Int64] = [0, 127, 128, 255, 256, 65535, 65536, 4_294_967_295, 4_294_967_296, -1, -32, -33, -128, -129]
        #expect(MsgValue.array(ints.map { .int($0) }).msgpack.hexString
            == "9e007fcc80ccffcd0100cdffffce00010000ceffffffffcf0000000100000000ffe0d0dfd080d1ff7f")
    }

    @Test func stringsSwitchToStr8At32Bytes() {
        #expect(MsgValue.string(String(repeating: "a", count: 31)).msgpack.hexString.hasPrefix("bf"))
        #expect(MsgValue.string(String(repeating: "a", count: 32)).msgpack.hexString.hasPrefix("d920"))
    }

    @Test func orderActionMatchesPython() {
        let action = HLActions.order([.init(asset: 3, isBuy: false, price: 91234, size: Decimal(string: "0.00123")!, reduceOnly: true, tif: .ioc)])
        #expect(action.msgpack.hexString == "83a474797065a56f72646572a66f72646572739186a16103a162c2a170a53931323334a173a7302e3030313233a172c3a17481a56c696d697481a3746966a3496f63a867726f7570696e67a26e61")
    }

    @Test func mapKeepsInsertionOrderInMsgpackAndJSON() {
        let action = HLActions.updateLeverage(asset: 3, isCross: true, leverage: 10)
        #expect(action.msgpack.hexString == "84a474797065ae7570646174654c65766572616765a5617373657403a7697343726f7373c3a86c657665726167650a")
        #expect(action.jsonString == #"{"type":"updateLeverage","asset":3,"isCross":true,"leverage":10}"#)
    }

    @Test func jsonEscapesQuotesAndControlCharacters() {
        #expect(MsgValue.string("a\"b\\c\n\u{01}").jsonString == #""a\"b\\c\n\u0001""#)
    }
}
