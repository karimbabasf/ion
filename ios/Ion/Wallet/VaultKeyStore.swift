import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum VaultError: Error, LocalizedError {
    case secureEnclaveUnavailable
    case missing
    case corrupt
    case alreadyExists
    /// Mac only: Touch ID is not usable right now and the person has not chosen the login password.
    case biometryUnavailable

    var errorDescription: String? {
        switch self {
        case .secureEnclaveUnavailable: "This \(ThisDevice.name) has no Secure Enclave, so Ion cannot hold a key on it."
        case .missing: "No vault key on this \(ThisDevice.name)."
        case .corrupt: "The vault key on this \(ThisDevice.name) could not be read."
        case .alreadyExists: "This \(ThisDevice.name) already holds a vault key."
        case .biometryUnavailable: "\(ThisDevice.biometry) is not available right now. Turn it on (or open the lid) and try again, or use your \(ThisDevice.secret) instead."
        }
    }
}

/// The vault key: a secp256k1 key that owns the Hyperliquid account. It withdraws and approves
/// agent keys, so it is the one key that can move money.
///
/// At rest it exists only as ciphertext. A P-256 key-agreement key lives in the Secure Enclave with
/// an access control of `.privateKeyUsage + .biometryCurrentSet`: the enclave refuses to use it
/// without a fresh Face ID from the currently enrolled faces (no passcode fallback, and adding a new
/// face locks it). The vault key is sealed to that key with ECIES (ephemeral P-256 ECDH, HKDF-SHA256,
/// AES-GCM with the address as associated data). Unwrapping needs the enclave to do the ECDH, so the
/// plaintext key exists in memory only inside `withVaultKey`, for one signature.
///
/// On a Mac the same holds with Touch ID; a Mac without Touch ID seals the enclave key under
/// `.privateKeyUsage + .userPresence`, so its login password unlocks it.
///
/// Consequence to know: re-enrolling Face ID or erasing the phone destroys the vault key. The
/// passkey-encrypted iCloud backup (after G1) is the recovery path, and the architecture requires it
/// before the first real deposit.
enum VaultKeyStore {
    private static let enclaveAccount = "vault.enclave-key"
    private static let wrappedAccount = "vault.wrapped"
    private static let addressAccount = "vault.address"
    private static let info = Data("ion.vault.v1".utf8)
    /// Mac only: "biometry" or "password", the access control the enclave key was made with.
    private static let authAccount = "vault.auth"

    static var address: String? {
        (try? Keychain.get(addressAccount)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static var usesSecureEnclave: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    /// Generates the vault key on this device and stores it wrapped. Returns its address.
    /// `passwordFallback` (Mac only, chosen by the person) seals it under the login password when
    /// Touch ID is not usable; without it a Mac with no usable Touch ID refuses.
    static func create(passwordFallback: Bool = false) throws -> String {
        // Never overwrite: a second create would silently destroy the key that owns the account.
        guard address == nil, (try? Keychain.get(wrappedAccount)) == nil else { throw VaultError.alreadyExists }
        let vault = try SecpKey.generate()
        let recipient = try makeEnclaveKey(passwordFallback: passwordFallback)
        let blob = try wrap(vault.rawRepresentation, to: recipient, address: vault.address)
        try Keychain.set(blob, account: wrappedAccount)
        try Keychain.set(Data(vault.address.utf8), account: addressAccount)
        return vault.address
    }

    /// Asks for Face ID, unwraps the vault key, runs `body` with it, and lets it go. Runs off the
    /// main actor: the enclave ECDH blocks its thread.
    @concurrent
    static func withVaultKey<T: Sendable>(reason: String, _ body: @Sendable (SecpKey) throws -> T) async throws -> T {
        guard let address else { throw VaultError.missing }
        let context = try await DeviceAuth.biometric(reason: reason)
        guard let blob = try Keychain.get(wrappedAccount) else { throw VaultError.missing }
        let raw = try unwrap(blob, address: address, context: context)
        let key = try SecpKey(rawRepresentation: raw)
        guard key.address == address else { throw VaultError.corrupt }
        return try body(key)
    }

    /// True when the vault key was sealed under Touch ID or Face ID (every phone, and a Mac that
    /// had Touch ID when the key was made). False for a Mac that fell back to its login password.
    static var needsBiometry: Bool {
        (try? Keychain.get(authAccount)).map { String(decoding: $0, as: UTF8.self) != "password" } ?? true
    }

    static func deleteAll() {
        [enclaveAccount, wrappedAccount, addressAccount, authAccount].forEach { Keychain.delete($0) }
    }

    // MARK: enclave key

    private struct Recipient {
        let publicKey: P256.KeyAgreement.PublicKey
    }

    private static func makeEnclaveKey(passwordFallback: Bool) throws -> Recipient {
        #if targetEnvironment(simulator)
        // No Secure Enclave in the simulator: a software key in the Keychain stands in, and the
        // Face ID gate in DeviceAuth is the only lock. Device builds never compile this branch.
        let software = P256.KeyAgreement.PrivateKey()
        try Keychain.set(software.rawRepresentation, account: enclaveAccount)
        return Recipient(publicKey: software.publicKey)
        #else
        guard SecureEnclave.isAvailable else { throw VaultError.secureEnclaveUnavailable }
        #if os(macOS)
        // Touch ID, as on the phone. Touch ID that is only briefly unusable (closed lid, lockout)
        // must not quietly make a password-only key, so the login password (.userPresence) is used
        // only when the person chose it.
        let biometry = ThisDevice.hasBiometry
        guard biometry || passwordFallback else { throw VaultError.biometryUnavailable }
        let flags: SecAccessControlCreateFlags = biometry ? [.privateKeyUsage, .biometryCurrentSet] : [.privateKeyUsage, .userPresence]
        #else
        let flags: SecAccessControlCreateFlags = [.privateKeyUsage, .biometryCurrentSet]
        #endif
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &error
        ) else { throw KeychainError.accessControl }
        let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        // dataRepresentation is an enclave-encrypted handle that only this phone's enclave can use.
        try Keychain.set(enclave.dataRepresentation, account: enclaveAccount)
        #if os(macOS)
        // Remembered so DeviceAuth asks the right way.
        try Keychain.set(Data((biometry ? "biometry" : "password").utf8), account: authAccount)
        #endif
        return Recipient(publicKey: enclave.publicKey)
        #endif
    }

    private static func sharedSecret(with ephemeral: P256.KeyAgreement.PublicKey, context: LAContext) throws -> (SharedSecret, P256.KeyAgreement.PublicKey) {
        guard let handle = try Keychain.get(enclaveAccount) else { throw VaultError.missing }
        #if targetEnvironment(simulator)
        let software = try P256.KeyAgreement.PrivateKey(rawRepresentation: handle)
        return (try software.sharedSecretFromKeyAgreement(with: ephemeral), software.publicKey)
        #else
        let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: handle, authenticationContext: context)
        return (try enclave.sharedSecretFromKeyAgreement(with: ephemeral), enclave.publicKey)
        #endif
    }

    // MARK: ECIES

    private static func symmetricKey(_ secret: SharedSecret, ephemeral: P256.KeyAgreement.PublicKey, recipient: P256.KeyAgreement.PublicKey) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: ephemeral.x963Representation,
            sharedInfo: info + recipient.x963Representation,
            outputByteCount: 32)
    }

    /// ephemeral public key (65 bytes, X9.63) || AES-GCM combined (nonce, ciphertext, tag).
    private static func wrap(_ secret: Data, to recipient: Recipient, address: String) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient.publicKey)
        let key = symmetricKey(shared, ephemeral: ephemeral.publicKey, recipient: recipient.publicKey)
        let box = try AES.GCM.seal(secret, using: key, authenticating: Data(address.utf8))
        guard let combined = box.combined else { throw VaultError.corrupt }
        return ephemeral.publicKey.x963Representation + combined
    }

    private static func unwrap(_ blob: Data, address: String, context: LAContext) throws -> Data {
        guard blob.count > 65 else { throw VaultError.corrupt }
        let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: blob.prefix(65))
        let (shared, recipient) = try sharedSecret(with: ephemeral, context: context)
        let key = symmetricKey(shared, ephemeral: ephemeral, recipient: recipient)
        let box = try AES.GCM.SealedBox(combined: blob.dropFirst(65))
        return try AES.GCM.open(box, using: key, authenticating: Data(address.utf8))
    }
}
