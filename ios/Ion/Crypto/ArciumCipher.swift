import CryptoKit
import Foundation

enum ArciumCipherError: Error {
    case badLength, nonCanonical, notU128, lowOrderPoint
}

/// What goes on chain for an encrypted input: the ephemeral X25519 public key, the nonce and one
/// 32-byte little-endian ciphertext per value.
struct ArciumCiphertext: Sendable {
    let publicKey: Data
    let nonce: UInt128
    let ciphertexts: [Data]
}

/// Encryption to an Arcium MXE, byte-compatible with @arcium-hq/client 0.16.0
/// (`new RescueCipher(x25519.getSharedSecret(priv, mxePub))`).
enum ArciumCipher {
    /// X25519(priv, peer) raw 32 bytes; throws lowOrderPoint on all-zero output.
    static func sharedSecret(_ priv: Curve25519.KeyAgreement.PrivateKey, peer: Data) throws -> Data {
        guard peer.count == 32 else { throw ArciumCipherError.badLength }
        let shared: Data
        do {
            let peerKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
            shared = try priv.sharedSecretFromKeyAgreement(with: peerKey).withUnsafeBytes { Data($0) }
        } catch {
            // A 32-byte key only fails agreement when it is a low-order point.
            throw ArciumCipherError.lowOrderPoint
        }
        guard shared.contains(where: { $0 != 0 }) else { throw ArciumCipherError.lowOrderPoint }
        return shared
    }

    /// Fresh ephemeral key and a random nonce below 2^64, as relayer/src/ion.ts encryptForMxe does.
    static func encrypt(_ values: [UInt128], to peerPublicKey: Data) throws -> ArciumCiphertext {
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let shared = try sharedSecret(ephemeral, peer: peerPublicKey)
        var rng = SystemRandomNumberGenerator()
        let nonce = UInt128(rng.next() as UInt64)
        return ArciumCiphertext(
            publicKey: ephemeral.publicKey.rawRepresentation,
            nonce: nonce,
            ciphertexts: try encrypt(values, sharedSecret: shared, nonce: nonce))
    }

    static func encrypt(_ values: [UInt128], sharedSecret: Data, nonce: UInt128) throws -> [Data] {
        guard sharedSecret.count == 32 else { throw ArciumCipherError.badLength }
        return RescueCipher(sharedSecret: sharedSecret).encrypt(values.map(Fe.init), nonce: nonce).map(\.le32)
    }

    /// Throws notU128 if a plaintext is 2^128 or more, nonCanonical if a ciphertext is not below p.
    static func decrypt(_ ciphertexts: [Data], sharedSecret: Data, nonce: UInt128, startIndex: Int = 0) throws -> [UInt128] {
        guard sharedSecret.count == 32, startIndex >= 0 else { throw ArciumCipherError.badLength }
        let elements = try ciphertexts.map { ct -> Fe in
            guard ct.count == 32 else { throw ArciumCipherError.badLength }
            guard let fe = Fe(canonicalLE: ct) else { throw ArciumCipherError.nonCanonical }
            return fe
        }
        return try RescueCipher(sharedSecret: sharedSecret).decrypt(elements, nonce: nonce, start: startIndex).map {
            guard let v = $0.uint128 else { throw ArciumCipherError.notU128 }
            return v
        }
    }
}

/// The ion program's StopData, as the phone encrypts it for a hidden stop.
struct HiddenStopPlaintext: Sendable {
    var keyId: UInt64
    var coin: UInt8
    var isBuy: Bool
    var above: Bool
    var reduceOnly: Bool
    var trigger: UInt64
    var size: UInt64
    var cancelKey: UInt128

    /// relayer/src/ion.ts stopValues order: key_id, coin, is_buy, above, reduce_only, trigger,
    /// size, cancel_key.
    var values: [UInt128] {
        [UInt128(keyId), UInt128(coin), isBuy ? 1 : 0, above ? 1 : 0, reduceOnly ? 1 : 0,
         UInt128(trigger), UInt128(size), cancelKey]
    }
}
