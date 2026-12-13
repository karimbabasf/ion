import Foundation
import LocalAuthentication
import Security

/// The fast key: a Hyperliquid agent (API wallet) key. The vault key approves it once with
/// approveAgent; after that it signs orders, cancels and leverage changes. Hyperliquid forbids an
/// agent from withdrawing, transferring or approving another agent, which is why this key may sit in
/// the Keychain and stay in memory for a trading session.
///
/// On a device the item carries a `.userPresence` access control, so reading it needs Face ID or
/// the passcode: once per session, when the app unlocks trading. Hyperliquid's docs warn against
/// reusing agent addresses (a deregistered agent's nonce state can be pruned and old signatures
/// replayed), so rotation always makes a fresh key.
enum FastKeyStore {
    private static let keyAccount = "fast.key"
    private static let addressAccount = "fast.address"
    private static let approvedKey = "fast.approved"

    static var address: String? {
        (try? Keychain.get(addressAccount)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Whether the vault approved the current fast key. A cache of what Hyperliquid says; the app
    /// re-reads the venue's agent list on launch.
    static var isApproved: Bool {
        get { UserDefaults.standard.string(forKey: approvedKey) == address && address != nil }
        set { UserDefaults.standard.set(newValue ? address : nil, forKey: approvedKey) }
    }

    /// Makes and stores a new fast key. The caller keeps the returned key in memory for this
    /// session, so a fresh key needs no unlock prompt.
    @discardableResult
    static func createFresh() throws -> SecpKey {
        let key = try SecpKey.generate()
        try store(key)
        return key
    }

    /// Replaces the stored fast key. Rotation calls this only after the venue accepted the new
    /// key's approval, so a cancelled or failed approval never costs the key that works today.
    static func store(_ key: SecpKey) throws {
        try Keychain.set(key.rawRepresentation, account: keyAccount, accessControl: try accessControl())
        try Keychain.set(Data(key.address.utf8), account: addressAccount)
        UserDefaults.standard.removeObject(forKey: approvedKey)
    }

    /// Reads the key once for this session. Face ID or passcode on a device.
    @concurrent
    static func unlock(reason: String) async throws -> SecpKey {
        try read(context: try await DeviceAuth.owner(reason: reason))
    }

    /// The read behind `unlock`. On a device the item's access control refuses it without the
    /// evaluated context; tests call it directly because a passcode sheet cannot be answered there.
    static func read(context: LAContext?) throws -> SecpKey {
        guard let raw = try Keychain.get(keyAccount, context: context) else { throw VaultError.missing }
        let key = try SecpKey(rawRepresentation: raw)
        guard key.address == address else { throw VaultError.corrupt }
        return key
    }

    static func deleteAll() {
        [keyAccount, addressAccount].forEach(Keychain.delete)
        UserDefaults.standard.removeObject(forKey: approvedKey)
    }

    private static func accessControl() throws -> SecAccessControl? {
        #if targetEnvironment(simulator)
        // The simulator keychain has no passcode to bind to; DeviceAuth gates the read instead.
        return nil
        #else
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, &error
        ) else { throw KeychainError.accessControl }
        return access
        #endif
    }
}
