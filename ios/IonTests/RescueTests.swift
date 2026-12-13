import CryptoKit
import Foundation
import Testing
@testable import Ion

private func strings(_ any: Any?) -> [String] { any as? [String] ?? [] }

struct FieldTests {
    @Test func alphaInverseInvertsAlpha() {
        let x = Fe(123_456_789)
        #expect(Rescue.powAlphaInverse(Rescue.powAlpha(x)) == x)
        #expect(Rescue.powAlpha(Rescue.powAlphaInverse(x)) == x)
    }

    @Test func le48ReductionMatchesDefinition() {
        // 2^256 + 5 = 38 + 5 (mod p).
        var b = [UInt8](repeating: 0, count: 48)
        b[0] = 5
        b[32] = 1
        #expect(Fe(reducingLE48: b) == Fe(43))
    }

    @Test func pMinusOneWrapsToZero() {
        let pMinus1 = Fe(decimal: "57896044618658097711785492504343953926634992332820282019728792003956564819948")
        #expect(pMinus1 + .one == .zero)
        #expect(pMinus1 * pMinus1 == .one)
        #expect(-Fe.one == pMinus1)
        #expect(Fe(7) * Fe(7).inverse == .one)
    }

    @Test func nonCanonicalEncodingIsRejected() throws {
        var p = Data(repeating: 0xFF, count: 32)
        p[0] = 0xED
        p[31] = 0x7F
        #expect(Fe(canonicalLE: p) == nil)
        p[0] = 0xEC
        #expect(Fe(canonicalLE: p) != nil)
    }
}

/// Arcium's TS client produced rescue_ts.json; every key, plaintext, ciphertext and digest must
/// match, including positions past the first 5-element block. Parameterized so the 36 cases run in
/// parallel: Debug builds of the field arithmetic are slow.
struct RescueVectorTests {
    private static func vectors(_ key: String) throws -> [[String: Any]] {
        try #require(try VectorFiles.json("rescue_ts")[key] as? [[String: Any]])
    }

    private static func sharedSecret(kdf index: Int) throws -> Data {
        let k = try vectors("kdf")[index]
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(hex: k["priv"] as! String))
        return try ArciumCipher.sharedSecret(priv, peer: Data(hex: k["peer_pub"] as! String))
    }

    @Test func vectorCounts() throws {
        #expect(try Self.vectors("kdf").count == 6)
        #expect(try Self.vectors("cases").count == 36)
        #expect(try Self.vectors("hashes").count == 16)
    }

    @Test(arguments: 0..<6) func keyDerivation(_ index: Int) throws {
        let k = try Self.vectors("kdf")[index]
        let shared = try Self.sharedSecret(kdf: index)
        #expect(shared.hexString == k["shared"] as? String, "x25519")
        #expect(RescueCipher(sharedSecret: shared).key == strings(k["key"]).map(Fe.init(decimal:)))
    }

    @Test(arguments: 0..<36) func cipherCase(_ n: Int) throws {
        let c = try Self.vectors("cases")[n]
        let shared = try Self.sharedSecret(kdf: c["kdf"] as! Int)
        let cipher = RescueCipher(sharedSecret: shared)
        let nonceLE = try Data(hex: c["nonce"] as! String)
        let nonce = nonceLE.reversed().reduce(UInt128(0)) { $0 << 8 | UInt128($1) }
        let pt = strings(c["plaintext"]).map(Fe.init(decimal:))
        let ctBytes = try strings(c["ciphertext"]).map { try Data(hex: $0) }
        let ct = ctBytes.map { Fe(canonicalLE: $0)! }
        #expect(cipher.encrypt(pt, nonce: nonce) == ct, "encrypt")
        #expect(cipher.decrypt(ct, nonce: nonce) == pt, "decrypt")
        for start in 0..<ct.count {
            #expect(cipher.decrypt(Array(ct[start...]), nonce: nonce, start: start) == Array(pt[start...]),
                    "decrypt at \(start)")
        }
        // The public API on the same case: byte output, and decrypt when every value fits u128.
        let fits = pt.map(\.uint128)
        if !fits.contains(nil) {
            let values = fits.map { $0! }
            #expect(try ArciumCipher.encrypt(values, sharedSecret: shared, nonce: nonce) == ctBytes, "api encrypt")
            #expect(try ArciumCipher.decrypt(ctBytes, sharedSecret: shared, nonce: nonce) == values, "api decrypt")
        } else {
            #expect(throws: ArciumCipherError.notU128) {
                try ArciumCipher.decrypt(ctBytes, sharedSecret: shared, nonce: nonce)
            }
        }
    }

    @Test(arguments: 0..<16) func primeHash(_ n: Int) throws {
        let h = try Self.vectors("hashes")[n]
        let msg = strings(h["message"]).map(Fe.init(decimal:))
        #expect(msg.count == n)
        #expect(Rescue.primeHash(msg) == strings(h["digest"]).map(Fe.init(decimal:)))
    }
}

struct ArciumCipherTests {
    /// StopData encrypted by the Arcium client with a fixed ephemeral key and nonce
    /// (scripts/vectors/gen-stop.mjs): Swift must produce the same bytes.
    @Test func stopDataMatchesTheArciumClient() throws {
        let v = try VectorFiles.json("stop_ts")
        let cases = try #require(v["cases"] as? [[String: Any]])
        #expect(cases.count == 3)
        for c in cases {
            let s = try #require(c["stop"] as? [String: Any])
            let stop = HiddenStopPlaintext(
                keyId: UInt64(s["keyId"] as! String)!, coin: UInt8(s["coin"] as! Int),
                isBuy: s["isBuy"] as! Bool, above: s["above"] as! Bool, reduceOnly: s["reduceOnly"] as! Bool,
                trigger: UInt64(s["trigger"] as! String)!, size: UInt64(s["size"] as! String)!,
                cancelKey: UInt128(s["cancelKey"] as! String)!)
            #expect(stop.values == strings(c["values"]).map { UInt128($0)! })

            let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(hex: c["priv"] as! String))
            #expect(priv.publicKey.rawRepresentation.hexString == c["pub"] as? String)
            let shared = try ArciumCipher.sharedSecret(priv, peer: Data(hex: c["mxe_pub"] as! String))
            #expect(shared.hexString == c["shared"] as? String)
            let nonce = UInt128(c["nonce"] as! String)!
            #expect(nonce < UInt128(1) << 64)
            let cts = try ArciumCipher.encrypt(stop.values, sharedSecret: shared, nonce: nonce)
            #expect(cts.map(\.hexString) == strings(c["ciphertexts"]))
            #expect(try ArciumCipher.decrypt(cts, sharedSecret: shared, nonce: nonce) == stop.values)
            // A stop's last two values on their own, as the watcher reads a slice.
            #expect(try ArciumCipher.decrypt(Array(cts[6...]), sharedSecret: shared, nonce: nonce, startIndex: 6)
                    == Array(stop.values[6...]))
        }
    }

    @Test func ephemeralEncryptionRoundTripsThroughThePeer() throws {
        let peer = Curve25519.KeyAgreement.PrivateKey()
        let stop = HiddenStopPlaintext(keyId: 9, coin: 4, isBuy: true, above: false, reduceOnly: true,
                                       trigger: 3_500_000_000, size: 20_000, cancelKey: .max)
        let a = try ArciumCipher.encrypt(stop.values, to: peer.publicKey.rawRepresentation)
        let b = try ArciumCipher.encrypt(stop.values, to: peer.publicKey.rawRepresentation)
        #expect(a.publicKey.count == 32 && a.ciphertexts.allSatisfy { $0.count == 32 })
        #expect(a.nonce < UInt128(1) << 64)
        #expect(a.publicKey != b.publicKey && a.ciphertexts != b.ciphertexts)
        let shared = try ArciumCipher.sharedSecret(peer, peer: a.publicKey)
        #expect(try ArciumCipher.decrypt(a.ciphertexts, sharedSecret: shared, nonce: a.nonce) == stop.values)
    }

    @Test func malformedInputsThrow() throws {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        #expect(throws: ArciumCipherError.lowOrderPoint) { try ArciumCipher.sharedSecret(priv, peer: Data(count: 32)) }
        #expect(throws: ArciumCipherError.badLength) { try ArciumCipher.sharedSecret(priv, peer: Data(count: 31)) }
        let shared = Data(repeating: 7, count: 32)
        #expect(throws: ArciumCipherError.badLength) {
            try ArciumCipher.decrypt([Data(count: 31)], sharedSecret: shared, nonce: 1)
        }
        var p = Data(repeating: 0xFF, count: 32)
        p[0] = 0xED
        p[31] = 0x7F
        #expect(throws: ArciumCipherError.nonCanonical) {
            try ArciumCipher.decrypt([p], sharedSecret: shared, nonce: 1)
        }
    }
}
