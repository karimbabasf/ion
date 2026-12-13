import Foundation
import P256K
import Security

/// A recoverable ECDSA signature in the shape Hyperliquid posts: r and s as 32-byte big-endian
/// integers, v as 27 or 28.
struct EVMSignature: Equatable, Sendable {
    let r: Data
    let s: Data
    let v: UInt8

    var wire: MsgValue {
        .object(["r": .string(r.hex0x), "s": .string(s.hex0x), "v": .int(Int64(v))])
    }
}

enum SecpKeyError: Error {
    case invalidKey
    case randomFailed(OSStatus)
    case signingFailed
}

/// A secp256k1 private key and the Ethereum address it controls.
///
/// The raw scalar never leaves this type except through `rawRepresentation`, which only the
/// wallet stores call to wrap or persist it. The P256K key is immutable after init, which is what
/// makes the unchecked Sendable safe.
struct SecpKey: @unchecked Sendable {
    private let key: P256K.Recovery.PrivateKey
    /// Lowercase 0x address. Hyperliquid hashes addresses as text in places, so case matters.
    let address: String

    init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else { throw SecpKeyError.invalidKey }
        do {
            key = try P256K.Recovery.PrivateKey(dataRepresentation: rawRepresentation, format: .uncompressed)
        } catch {
            throw SecpKeyError.invalidKey
        }
        let publicKey = key.publicKey.dataRepresentation
        guard publicKey.count == 65, publicKey.first == 0x04 else { throw SecpKeyError.invalidKey }
        address = Keccak256.hash(publicKey.dropFirst()).suffix(20).hex0x
    }

    /// 32 bytes from the system CSPRNG. A value outside the curve order (odds about 2^-128) is
    /// rejected by libsecp256k1 and redrawn.
    static func generate() throws -> SecpKey {
        for _ in 0..<8 {
            var bytes = Data(count: 32)
            let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
            guard status == errSecSuccess else { throw SecpKeyError.randomFailed(status) }
            if let key = try? SecpKey(rawRepresentation: bytes) { return key }
        }
        throw SecpKeyError.invalidKey
    }

    var rawRepresentation: Data { key.dataRepresentation }

    /// Signs a 32-byte digest that is already hashed (an EIP-712 digest). RFC 6979 nonces and
    /// low-s from libsecp256k1, the same as eth_account, so signatures match the SDK byte for byte.
    func sign(digest: Data) throws -> EVMSignature {
        guard digest.count == 32 else { throw SecpKeyError.signingFailed }
        let hashDigest = try HashDigest(Array(digest))
        let compact = try key.signature(for: hashDigest).compactRepresentation
        let rs = compact.signature
        guard rs.count == 64, (0...1).contains(compact.recoveryId) else { throw SecpKeyError.signingFailed }
        return EVMSignature(r: Data(rs.prefix(32)), s: Data(rs.suffix(32)), v: UInt8(27 + compact.recoveryId))
    }
}
