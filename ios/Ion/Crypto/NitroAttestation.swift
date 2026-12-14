import CryptoKit
import Foundation
import Security

/// The published measurements of the watcher's enclave image, lowercase hex, 96 characters each.
struct WatcherPCRs: Sendable, Equatable {
    let pcr0: String
    let pcr1: String
    let pcr2: String
    /// Measurements of an image that is not the real watcher (it refuses to run). Pinned so the
    /// app ships the file it will check against, never trusted: every document fails against it.
    var isPlaceholder = false

    /// watcher/pcrs.json `measurements` (production image, source commit 6cbe1f3, fix round B).
    static let production = WatcherPCRs(
        pcr0: "6336f9d568b2fdcb95a1bbb6b840f131c862e4a5dcce3b69c4571735660b7ccf74434507f12168c399fa90220da48434",
        pcr1: "3b4a7e1b5f13c5a1000b3ed32ef8995ee13e9876329f9bc72650b918329ef9cf4e2e4d1e1e37375dab0ba56ba0974d03",
        pcr2: "6429c3999f25b6d2729a70ead82364f23ee01a22aa70920423b1ba63b559670d04c73d1bbd81f595ee27cec771e30355")
}

enum AttestationError: Error, Equatable, LocalizedError {
    case malformed(String)
    case pinnedRootCorrupt
    case wrongRoot
    case chainInvalid(String)
    case signatureInvalid
    case debugMode
    case pcrMismatch(Int)
    case nonceMismatch
    case publicKeyMismatch
    case userDataMismatch
    case stale
    case badAddress
    case noPublishedImage

    var errorDescription: String? {
        switch self {
        case .malformed(let why): "The watcher's attestation could not be read (\(why))."
        case .pinnedRootCorrupt: "This build of Ion carries a damaged copy of Amazon's root certificate."
        case .wrongRoot: "The watcher's attestation is not signed by Amazon's Nitro root certificate."
        case .chainInvalid(let why): "The watcher's certificate chain does not check out (\(why))."
        case .signatureInvalid: "The watcher's attestation signature is not valid."
        case .debugMode: "The watcher is running in debug mode, which does not protect its keys."
        case .pcrMismatch(let i): "The watcher's image does not match the published build (PCR\(i))."
        case .nonceMismatch: "The watcher's attestation answers a different request."
        case .publicKeyMismatch: "The watcher's attestation is for a different key."
        case .userDataMismatch: "The watcher's answer is not bound to this request."
        case .stale: "The watcher's attestation is too old."
        case .badAddress: "The watcher returned an address that is not lowercase hex."
        case .noPublishedImage: "No watcher image is published for this network yet."
        }
    }
}

/// Verifies an AWS Nitro Enclaves attestation document (COSE_Sign1, ES384) the way
/// watcher/verify/attestation.ts does.
///
/// Chain check: SecTrust with the pinned AWS root as its only anchor, network fetch off and the
/// verify date set to the document's timestamp, then the chain it built must be exactly the
/// document's (leaf, cabundle reversed). SecTrust covers each signature, issuer names, CA flags,
/// path lengths and validity, which hand-parsing DER would have to reimplement; CryptoKit P384
/// then checks the COSE signature with the leaf's key.
enum NitroAttestation {
    struct Verified: Sendable {
        let moduleId: String
        let timestamp: Date
        let pcrs: [Int: Data]
        let publicKey: Data?
        let userData: Data?
        let nonce: Data?
    }

    /// AWS Nitro root G1 (docs.aws.amazon.com/enclaves/latest/user/verify-root.html).
    static let awsRootG1 = Data(base64Encoded: """
        MIICETCCAZagAwIBAgIRAPkxdWgbkK/hHUbMtOTn+FYwCgYIKoZIzj0EAwMwSTELMAkGA1UEBhMCVVMxDzANBgNVBAoMBkFtYXpv\
        bjEMMAoGA1UECwwDQVdTMRswGQYDVQQDDBJhd3Mubml0cm8tZW5jbGF2ZXMwHhcNMTkxMDI4MTMyODA1WhcNNDkxMDI4MTQyODA1\
        WjBJMQswCQYDVQQGEwJVUzEPMA0GA1UECgwGQW1hem9uMQwwCgYDVQQLDANBV1MxGzAZBgNVBAMMEmF3cy5uaXRyby1lbmNsYXZl\
        czB2MBAGByqGSM49AgEGBSuBBAAiA2IABPwCVOumCMHzaHDimtqQvkY4MpJzbolL//Zy2YlES1BR5TSksfbb48C8WBoyt7F2Bw7e\
        EtaaP+ohG2bnUs990d0JX28TcPQXCEPZ3BABIeTPYwEoCWZEh8l5YoQwTcU/9KNCMEAwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4E\
        FgQUkCW1DdkFR+eWw5b6cp3PmanfS5YwDgYDVR0PAQH/BAQDAgGGMAoGCCqGSM49BAMDA2kAMGYCMQCjfy+Rocm9Xue4YnwWmNJV\
        A44fA0P5W2OpYow9OYCVRaEevL8uO1XYru5xtMPWrfMCMQCi85sWBbJwKKXdS6BptQFuZbT73o/gBh1qUxl/nNr12UO8Yfwr6wPL\
        b+6NIwLz3/Y=
        """)!
    /// SHA-256 of the DER above, as AWS publishes it.
    static let awsRootG1SHA256 = "641a0321a3e244efe456463195d606317ed7cdcc3c1756e09893f3c68f79bb5b"

    static func verify(
        document: Data, pcrs: WatcherPCRs, nonce: Data?, publicKey: Data?, userData: Data?,
        maxAge: TimeInterval?, now: Date = Date()
    ) throws -> Verified {
        try verify(document: document, pcrs: pcrs, nonce: nonce, publicKey: publicKey, userData: userData,
                   maxAge: maxAge, now: now, root: awsRootG1, rootSHA256: awsRootG1SHA256)
    }

    /// `root` and `rootSHA256` are parameters only so tests can pin something else.
    static func verify(
        document: Data, pcrs expected: WatcherPCRs, nonce: Data?, publicKey: Data?, userData: Data?,
        maxAge: TimeInterval?, now: Date, root: Data, rootSHA256: String
    ) throws -> Verified {
        guard Data(SHA256.hash(data: root)).hexString == rootSHA256 else { throw AttestationError.pinnedRootCorrupt }
        guard !expected.isPlaceholder else { throw AttestationError.noPublishedImage }

        let cose: [CBOR]
        do {
            var outer = try CBOR.decode(document)
            if case .tagged(let tag, let inner) = outer {
                guard tag == 18 else { throw AttestationError.malformed("unexpected CBOR tag \(tag)") }
                outer = inner
            }
            guard case .array(let a) = outer, a.count == 4 else { throw AttestationError.malformed("not a COSE_Sign1 array") }
            cose = a
        } catch let e as CBOR.DecodeError {
            throw AttestationError.malformed(e.reason)
        }
        guard let protectedHeader = cose[0].data, let payload = cose[2].data, let signature = cose[3].data else {
            throw AttestationError.malformed("COSE fields are not byte strings")
        }
        let header: CBOR, body: CBOR
        do {
            header = try CBOR.decode(protectedHeader)
            body = try CBOR.decode(payload)
        } catch let e as CBOR.DecodeError {
            throw AttestationError.malformed(e.reason)
        }
        guard case .map(let h) = header, h[.unsigned(1)]?.int == -35 else {
            throw AttestationError.malformed("algorithm is not ES384")
        }
        guard signature.count == 96 else { throw AttestationError.malformed("ES384 signature must be 96 bytes") }
        guard case .map = body else { throw AttestationError.malformed("payload is not a map") }
        guard case .text(let moduleId)? = body["module_id"], !moduleId.isEmpty else {
            throw AttestationError.malformed("module_id missing")
        }
        guard body["digest"] == .text("SHA384") else { throw AttestationError.malformed("digest is not SHA384") }
        guard case .unsigned(let ms)? = body["timestamp"], ms > 0 else { throw AttestationError.malformed("timestamp missing") }
        let timestamp = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)

        guard let leafDER = body["certificate"]?.data else { throw AttestationError.malformed("certificate missing") }
        guard case .array(let bundleItems)? = body["cabundle"], !bundleItems.isEmpty else {
            throw AttestationError.malformed("cabundle missing")
        }
        let bundle = try bundleItems.map { item -> Data in
            guard let d = item.data else { throw AttestationError.malformed("cabundle entry is not bytes") }
            return d
        }
        guard bundle[0] == root else { throw AttestationError.wrongRoot }
        let leafKey = try verifyChain(leaf: leafDER, bundle: bundle, root: root, at: timestamp)

        guard let sig = try? P384.Signing.ECDSASignature(rawRepresentation: signature),
              leafKey.isValidSignature(sig, for: sigStructure(protectedHeader: protectedHeader, payload: payload))
        else { throw AttestationError.signatureInvalid }

        guard case .map(let pcrMap)? = body["pcrs"] else { throw AttestationError.malformed("pcrs missing") }
        var pcrs = [Int: Data]()
        for (k, v) in pcrMap {
            guard let i = k.int else { throw AttestationError.malformed("pcr index is not an integer") }
            guard let d = v.data, d.count == 48 else { throw AttestationError.malformed("PCR\(i) is not 48 bytes") }
            pcrs[i] = d
        }
        if let pcr0 = pcrs[0], pcr0.allSatisfy({ $0 == 0 }) { throw AttestationError.debugMode }
        for (i, want) in [(0, expected.pcr0), (1, expected.pcr1), (2, expected.pcr2)] {
            guard pcrs[i]?.hexString == want.lowercased() else { throw AttestationError.pcrMismatch(i) }
        }

        func optionalBytes(_ key: String) throws -> Data? {
            switch body[key] {
            case nil, .null?, .undefined?: return nil
            case .bytes(let d)?: return d
            default: throw AttestationError.malformed("\(key) is not a byte string")
            }
        }
        let gotPublicKey = try optionalBytes("public_key")
        let gotUserData = try optionalBytes("user_data")
        let gotNonce = try optionalBytes("nonce")
        if let publicKey, gotPublicKey != publicKey { throw AttestationError.publicKeyMismatch }
        if let userData, gotUserData != userData { throw AttestationError.userDataMismatch }
        if let nonce, gotNonce != nonce { throw AttestationError.nonceMismatch }
        if let maxAge, abs(now.timeIntervalSince(timestamp)) > maxAge { throw AttestationError.stale }
        return Verified(moduleId: moduleId, timestamp: timestamp, pcrs: pcrs, publicKey: gotPublicKey,
                        userData: gotUserData, nonce: gotNonce)
    }

    /// COSE Sig_structure for COSE_Sign1: ["Signature1", protected, external_aad = h'', payload].
    static func sigStructure(protectedHeader: Data, payload: Data) -> Data {
        func head(_ major: UInt8, _ n: Int) -> Data {
            switch n {
            case ..<24: return Data([major << 5 | UInt8(n)])
            case ..<0x100: return Data([major << 5 | 24, UInt8(n)])
            case ..<0x10000: return Data([major << 5 | 25, UInt8(n >> 8), UInt8(n & 0xFF)])
            default: return Data([major << 5 | 26]) + UInt32(n).bigEndianBytes
            }
        }
        let context = Data("Signature1".utf8)
        return head(4, 4) + head(3, context.count) + context + head(2, protectedHeader.count) + protectedHeader
            + head(2, 0) + head(2, payload.count) + payload
    }

    /// Returns the leaf's P-384 key once the chain leaf <- bundle[n-1] <- ... <- bundle[0] verifies
    /// at `date` with `root` as the only anchor.
    static func verifyChain(leaf: Data, bundle: [Data], root: Data, at date: Date) throws -> P384.Signing.PublicKey {
        func certificate(_ der: Data, _ name: String) throws -> SecCertificate {
            guard let c = SecCertificateCreateWithData(nil, der as CFData) else {
                throw AttestationError.malformed("\(name) is not a DER certificate")
            }
            return c
        }
        let leafCert = try certificate(leaf, "certificate")
        let chain = try [leafCert] + bundle.enumerated().reversed().map { try certificate($1, "cabundle[\($0)]") }
        let anchor = try certificate(root, "pinned root")

        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else { throw AttestationError.chainInvalid("trust object") }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, date as CFDate)
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            throw AttestationError.chainInvalid(error.map { CFErrorCopyDescription($0) as String } ?? "rejected")
        }
        // SecTrust may build a shorter path than the bundle; require exactly the document's chain.
        let built = (SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []).map {
            SecCertificateCopyData($0) as Data
        }
        guard built == [leaf] + Array(bundle.reversed()) else { throw AttestationError.chainInvalid("unexpected path") }

        guard let key = SecCertificateCopyKey(leafCert),
              let x963 = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let p384 = try? P384.Signing.PublicKey(x963Representation: x963)
        else { throw AttestationError.chainInvalid("leaf key is not P-384") }
        return p384
    }
}
