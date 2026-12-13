import CryptoKit
import Foundation

/// The phone's side of the watcher's trade_key request (watcher/verify/trade-key.ts): it learns the
/// agent address for a secret key_id without the relayer learning the key_id, and checks the
/// attested answer before approving that address.
///
/// box = ChaCha20-Poly1305(key = HKDF-SHA256(X25519(client, watcher), salt "ion-trade-key-v1"),
/// nonce = boxNonce, plaintext = key_id_le8 || challenge16), sent hex-encoded as
/// {type: "trade_key", rid, client_pub, box_nonce, box}.
struct TradeKeyRequest: Sendable {
    let clientPublicKey: Data
    let boxNonce: Data
    /// Ciphertext followed by the 16-byte tag.
    let box: Data
    let challenge: Data
    /// X25519(client, watcher). Secret: it keys user_data, which is what stops the relayer testing
    /// key_id guesses.
    let shared: Data
    let keyId: UInt64

    private static let label = Data("ion-trade-key-v1".utf8)

    static func build(
        watcherPublicKey: Data, keyId: UInt64, clientPrivate: Curve25519.KeyAgreement.PrivateKey? = nil,
        boxNonce: Data? = nil, challenge: Data? = nil
    ) throws -> TradeKeyRequest {
        let client = clientPrivate ?? Curve25519.KeyAgreement.PrivateKey()
        let shared = try ArciumCipher.sharedSecret(client, peer: watcherPublicKey)
        let boxNonce = boxNonce ?? Data(ChaChaPoly.Nonce())
        let challenge = challenge ?? SymmetricKey(size: .init(bitCount: 128)).withUnsafeBytes { Data($0) }
        guard boxNonce.count == 12, challenge.count == 16 else { throw ArciumCipherError.badLength }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), salt: label,
                                         info: Data(), outputByteCount: 32)
        let sealed = try ChaChaPoly.seal(littleEndian(keyId) + challenge, using: key,
                                         nonce: ChaChaPoly.Nonce(data: boxNonce))
        return TradeKeyRequest(clientPublicKey: client.publicKey.rawRepresentation, boxNonce: boxNonce,
                               box: sealed.ciphertext + sealed.tag, challenge: challenge, shared: shared, keyId: keyId)
    }

    /// HKDF-SHA256(shared, salt "ion-trade-key-v1", info "user_data" || key_id_le8 || address20).
    func userData(address: Data) -> Data {
        let info = Data("user_data".utf8) + Self.littleEndian(keyId) + address
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: shared), salt: Self.label, info: info,
                                      outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    /// Verifies the enclave's answer (attestation with nonce = challenge, public_key = watcher key, keyed user_data) and returns the lowercase 0x address.
    func check(
        address: String, document: Data, watcherPublicKey: Data, pcrs: WatcherPCRs,
        maxAge: TimeInterval = 300, now: Date = Date()
    ) throws -> String {
        guard address.count == 42, address.hasPrefix("0x"),
              address.utf8.dropFirst(2).allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }),
              let raw = try? Data(hex: address)
        else { throw AttestationError.badAddress }
        _ = try NitroAttestation.verify(document: document, pcrs: pcrs, nonce: challenge, publicKey: watcherPublicKey,
                                        userData: userData(address: raw), maxAge: maxAge, now: now)
        return address
    }

    private static func littleEndian(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
