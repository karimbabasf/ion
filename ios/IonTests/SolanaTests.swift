import Foundation
import Testing
@testable import Ion

/// Vectors/solana_ts.json from @solana/web3.js 1.99.0, @solana/spl-token 0.4.15 and bs58
/// (scripts/vectors/gen-solana.mjs).
struct SolanaTests {
    private static func vectors(_ key: String) throws -> [[String: Any]] {
        try #require(try VectorFiles.json("solana_ts")[key] as? [[String: Any]])
    }

    @Test func base58MatchesBs58() throws {
        let cases = try Self.vectors("base58")
        #expect(cases.count == 15)
        for c in cases {
            let bytes = try Data(hex: c["hex"] as! String)
            let text = c["b58"] as! String
            #expect(Base58.encode(bytes) == text, "\(text)")
            #expect(try Base58.decode(text) == bytes, "\(text)")
        }
    }

    @Test func base58RejectsCharactersOutsideTheAlphabet() {
        for bad in ["0", "O", "I", "l", "abc+", "1 1"] {
            #expect(throws: Base58Error.self, "\(bad)") { try Base58.decode(bad) }
        }
    }

    @Test func isOnCurveMatchesWeb3() throws {
        let cases = try Self.vectors("on_curve")
        #expect(cases.count == 40)
        let random = cases.prefix(24).filter { $0["on_curve"] as! Bool }.count
        #expect(random > 3 && random < 21, "random keys should be mixed")
        for c in cases {
            let key = try Data(hex: c["key"] as! String)
            #expect(SolanaPDA.isOnCurve(key) == c["on_curve"] as! Bool, "\(c["what"]!)")
        }
        #expect(!SolanaPDA.isOnCurve(Data(count: 31)))
    }

    @Test func programAddressesMatchWeb3() throws {
        let cases = try Self.vectors("pdas")
        #expect(cases.count == 8)
        for c in cases {
            let seeds = try (c["seeds"] as! [String]).map { try Data(hex: $0) }
            let found = try SolanaPDA.find(seeds: seeds, programId: Base58.decode(c["program"] as! String))
            #expect(Base58.encode(found.address) == c["address"] as? String, "\(c["what"]!)")
            #expect(Int(found.bump) == c["bump"] as? Int, "\(c["what"]!)")
        }
    }

    @Test func ionConfigAddress() throws {
        let found = try SolanaPDA.find(seeds: [Data("config".utf8)],
                                       programId: Base58.decode("BR8jULqULpPBtWS7gSqQRdBk87LcSYyVYg9QA3ZohauU"))
        #expect(Base58.encode(found.address) == "TQimkgykA2z8Z2VvZnQ5Z28KTzDna48bdwcb1ybcP4m")
    }

    @Test func rejectsBadSeedsAndProgramIds() {
        let program = Data(count: 32)
        #expect(throws: SolanaPDAError.seedTooLong) { try SolanaPDA.find(seeds: [Data(count: 33)], programId: program) }
        #expect(throws: SolanaPDAError.badLength) { try SolanaPDA.find(seeds: [], programId: Data(count: 31)) }
    }
}
