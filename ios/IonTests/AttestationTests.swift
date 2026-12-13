import CryptoKit
import Foundation
import Testing
@testable import Ion

/// The real production document in Vectors/attestation.json (watcher/verify/fixtures) and the
/// negative cases of watcher/verify/attestation.ts selfTest.
struct NitroAttestationTests {
    struct Fixture {
        let doc: Data
        let debugDoc: Data
        let nonce: Data
        let x25519: Data
    }

    static func fixture() throws -> Fixture {
        let fx = try VectorFiles.json("attestation")
        return Fixture(
            doc: try #require(Data(base64Encoded: fx["doc_b64"] as! String)),
            debugDoc: try #require(Data(base64Encoded: fx["debug_doc_b64"] as! String)),
            nonce: try Data(hex: fx["nonce"] as! String),
            x25519: try Data(hex: fx["x25519"] as! String))
    }

    private func verify(_ doc: Data, pcrs: WatcherPCRs = .production, nonce: Data?, publicKey: Data?,
                        maxAge: TimeInterval? = nil, now: Date = Date()) throws -> NitroAttestation.Verified {
        try NitroAttestation.verify(document: doc, pcrs: pcrs, nonce: nonce, publicKey: publicKey, userData: nil,
                                    maxAge: maxAge, now: now)
    }

    @Test func realDocumentPasses() throws {
        let fx = try Self.fixture()
        let v = try verify(fx.doc, nonce: fx.nonce, publicKey: fx.x25519)
        #expect(v.moduleId == "i-047aff760308b6dbd-enc01a26eb0332c5565")
        #expect(v.timestamp == Date(timeIntervalSince1970: 1_797_153_406.698))
        #expect(v.pcrs[0]?.hexString == WatcherPCRs.production.pcr0)
        #expect(v.pcrs[1]?.hexString == WatcherPCRs.production.pcr1)
        #expect(v.pcrs[2]?.hexString == WatcherPCRs.production.pcr2)
        #expect(v.publicKey == fx.x25519 && v.nonce == fx.nonce && v.userData == nil)
        // Fresh within the window when the clock is near the document's time.
        _ = try verify(fx.doc, nonce: fx.nonce, publicKey: fx.x25519, maxAge: 300, now: v.timestamp + 60)
    }

    @Test func productionPCRsAreThePublishedOnes() throws {
        let m = try #require(try VectorFiles.json("pcrs")["measurements"] as? [String: String])
        #expect(WatcherPCRs.production.pcr0 == m["PCR0"])
        #expect(WatcherPCRs.production.pcr1 == m["PCR1"])
        #expect(WatcherPCRs.production.pcr2 == m["PCR2"])
    }

    @Test func pinnedRootIsAWSNitroRootG1() {
        #expect(Data(SHA256.hash(data: NitroAttestation.awsRootG1)).hexString == NitroAttestation.awsRootG1SHA256)
    }

    @Test func rejectsAFlippedSignatureByte() throws {
        let fx = try Self.fixture()
        var d = fx.doc
        d[d.count - 1] ^= 1
        #expect(throws: AttestationError.signatureInvalid) { try verify(d, nonce: fx.nonce, publicKey: fx.x25519) }
    }

    @Test func rejectsAFlippedPayloadByte() throws {
        let fx = try Self.fixture()
        var d = fx.doc
        d[d.count / 2] ^= 1
        #expect(throws: AttestationError.self) { try verify(d, nonce: fx.nonce, publicKey: fx.x25519) }
    }

    @Test func rejectsAnotherPCR0() throws {
        let fx = try Self.fixture()
        let p = WatcherPCRs.production
        let other = WatcherPCRs(pcr0: String(repeating: "00", count: 48), pcr1: p.pcr1, pcr2: p.pcr2)
        #expect(throws: AttestationError.pcrMismatch(0)) {
            try verify(fx.doc, pcrs: other, nonce: fx.nonce, publicKey: fx.x25519)
        }
    }

    @Test func rejectsAnotherNonce() throws {
        let fx = try Self.fixture()
        #expect(throws: AttestationError.nonceMismatch) { try verify(fx.doc, nonce: Data(count: 32), publicKey: fx.x25519) }
    }

    @Test func rejectsAnotherPublicKey() throws {
        let fx = try Self.fixture()
        #expect(throws: AttestationError.publicKeyMismatch) { try verify(fx.doc, nonce: fx.nonce, publicKey: Data(count: 32)) }
    }

    @Test func rejectsAStaleDocument() throws {
        let fx = try Self.fixture()
        let t = Date(timeIntervalSince1970: 1_797_153_406.698)
        #expect(throws: AttestationError.stale) {
            try verify(fx.doc, nonce: fx.nonce, publicKey: fx.x25519, maxAge: 60, now: t + 3600)
        }
        #expect(throws: AttestationError.stale) {
            try verify(fx.doc, nonce: fx.nonce, publicKey: fx.x25519, maxAge: 60, now: t - 3600)
        }
    }

    @Test func rejectsADebugModeDocument() throws {
        let fx = try Self.fixture()
        #expect(throws: AttestationError.debugMode) { try verify(fx.debugDoc, nonce: nil, publicKey: nil) }
    }

    /// A self-signed P-384 certificate that is not AWS's (openssl, CN not-aws.nitro-enclaves).
    static let otherRoot = Data(base64Encoded: """
        MIIBtTCCATugAwIBAgIUWNvH7ea7XzK+u7yk1ct5gn+QflowCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWbm90LWF3cy5uaXRyby1l\
        bmNsYXZlczAgFw0yNjEyMTMxMDEyNDdaGA8yMTI2MTExOTEwMTI0N1owITEfMB0GA1UEAwwWbm90LWF3cy5uaXRyby1lbmNsYXZl\
        czB2MBAGByqGSM49AgEGBSuBBAAiA2IABKZaxbEMclPp3bo4XCl8c5sKjtklPpDG+3BYoq6ofda+XJVmlShN4WH960fW/xTVBzWH\
        ETcpcHvT2Lp4LrEvCf6UQ65RuxwYV+qzuLMAiVofB4JZA40ooyHLxJD7C3x636MyMDAwHQYDVR0OBBYEFDzOGeJ+V03AzcNDtRcU\
        STcpDX0aMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwIDaAAwZQIwNfxUahzi7CQucwXNar3nYqJvJf64aKS42AJSQ2dfO5l4\
        TupmjXxwKp/niFxin6RzAjEApvhavxkW082vt1Sc4P57GoGeTIe7Vr+7LCDNO6auU99f4Ip31NEIRu5jm6zkzKJb
        """)!

    @Test func rejectsAnotherRoot() throws {
        let fx = try Self.fixture()
        let sha = Data(SHA256.hash(data: Self.otherRoot)).hexString
        #expect(throws: AttestationError.wrongRoot) {
            try NitroAttestation.verify(document: fx.doc, pcrs: .production, nonce: nil, publicKey: nil, userData: nil,
                                        maxAge: nil, now: Date(), root: Self.otherRoot, rootSHA256: sha)
        }
        #expect(throws: AttestationError.pinnedRootCorrupt) {
            try NitroAttestation.verify(document: fx.doc, pcrs: .production, nonce: nil, publicKey: nil, userData: nil,
                                        maxAge: nil, now: Date(), root: NitroAttestation.awsRootG1, rootSHA256: sha)
        }
    }

    /// The chain is checked at the document's time: the same chain a year later (leaf expired) or
    /// anchored on another root fails.
    @Test func chainIsCheckedAtTheGivenTimeAndRoot() throws {
        let fx = try Self.fixture()
        guard case .array(let cose) = try CBOR.decode(fx.doc), let payload = cose[2].data,
              case .array(let items)? = try CBOR.decode(payload)["cabundle"],
              let leaf = try CBOR.decode(payload)["certificate"]?.data
        else { Issue.record("fixture shape"); return }
        let bundle = items.compactMap(\.data)
        let t = Date(timeIntervalSince1970: 1_797_153_406.698)
        _ = try NitroAttestation.verifyChain(leaf: leaf, bundle: bundle, root: NitroAttestation.awsRootG1, at: t)
        #expect(throws: AttestationError.self) {
            try NitroAttestation.verifyChain(leaf: leaf, bundle: bundle, root: NitroAttestation.awsRootG1, at: t + 86_400 * 365)
        }
        #expect(throws: AttestationError.self) {
            try NitroAttestation.verifyChain(leaf: leaf, bundle: bundle, root: Self.otherRoot, at: t)
        }
        // A leaf presented without its intermediates does not chain.
        #expect(throws: AttestationError.self) {
            try NitroAttestation.verifyChain(leaf: leaf, bundle: [bundle[0]], root: NitroAttestation.awsRootG1, at: t)
        }
    }

    @Test func errorsReadAsPlainEnglish() {
        #expect(AttestationError.pcrMismatch(0).errorDescription == "The watcher's image does not match the published build (PCR0).")
        #expect(AttestationError.debugMode.localizedDescription.contains("debug mode"))
    }
}

/// watcher/verify/fixtures/trade-key-vector.json (written by the Rust side) and the checkResponse
/// negative cases of watcher/verify/trade-key.ts selfTest.
struct TradeKeyTests {
    @Test func boxAndUserDataMatchTheRustVector() throws {
        let v = try VectorFiles.json("trade-key-vector")
        let h = { (k: String) in try Data(hex: v[k] as! String) }
        let request = try TradeKeyRequest.build(
            watcherPublicKey: h("watcher_pub"), keyId: UInt64(v["key_id"] as! String)!,
            clientPrivate: Curve25519.KeyAgreement.PrivateKey(rawRepresentation: h("client_priv")),
            boxNonce: h("box_nonce"), challenge: h("challenge"))
        #expect(request.box.hexString == v["box"] as? String)
        #expect(request.clientPublicKey.hexString == v["client_pub"] as? String)
        #expect(request.userData(address: try Data(hex: v["address"] as! String)).hexString == v["user_data"] as? String)
    }

    @Test func freshRequestOpensWithTheSharedKey() throws {
        let watcher = Curve25519.KeyAgreement.PrivateKey()
        let request = try TradeKeyRequest.build(watcherPublicKey: watcher.publicKey.rawRepresentation, keyId: 0x0102_0304_0506_0708)
        #expect(request.boxNonce.count == 12 && request.challenge.count == 16 && request.box.count == 24 + 16)
        // The enclave's side: same shared secret from its own key, then open the box.
        let shared = try ArciumCipher.sharedSecret(watcher, peer: request.clientPublicKey)
        #expect(shared == request.shared)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), salt: Data("ion-trade-key-v1".utf8),
                                         info: Data(), outputByteCount: 32)
        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: request.boxNonce),
                                           ciphertext: request.box.prefix(24), tag: request.box.suffix(16))
        let opened = try ChaChaPoly.open(box, using: key)
        #expect(opened == Data([8, 7, 6, 5, 4, 3, 2, 1]) + request.challenge)
    }

    @Test func rejectsALowOrderWatcherKey() {
        #expect(throws: ArciumCipherError.lowOrderPoint) { try TradeKeyRequest.build(watcherPublicKey: Data(count: 32), keyId: 1) }
    }

    private func request(_ fx: NitroAttestationTests.Fixture) -> TradeKeyRequest {
        TradeKeyRequest(clientPublicKey: Data(count: 32), boxNonce: Data(count: 12), box: Data(),
                        challenge: fx.nonce.prefix(16), shared: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), keyId: 7)
    }

    @Test func rejectsAnAttestDocumentReplayedAsATradeKeyAnswer() throws {
        let fx = try NitroAttestationTests.fixture()
        // It carries the watcher's key but no keyed user_data (and another nonce).
        #expect(throws: AttestationError.userDataMismatch) {
            try request(fx).check(address: "0x" + String(repeating: "11", count: 20), document: fx.doc,
                                  watcherPublicKey: fx.x25519, pcrs: .production, maxAge: .greatestFiniteMagnitude)
        }
    }

    @Test func rejectsAnUppercaseOrMalformedAddress() throws {
        let fx = try NitroAttestationTests.fixture()
        for address in ["0x" + String(repeating: "AB", count: 20), String(repeating: "ab", count: 21),
                        "0x" + String(repeating: "a", count: 39), "0x" + String(repeating: "g", count: 40)] {
            #expect(throws: AttestationError.badAddress, "\(address)") {
                try request(fx).check(address: address, document: fx.doc, watcherPublicKey: fx.x25519,
                                      pcrs: .production, maxAge: .greatestFiniteMagnitude)
            }
        }
    }
}
