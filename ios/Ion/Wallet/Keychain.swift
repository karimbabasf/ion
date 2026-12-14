import Foundation
import LocalAuthentication
import Security

enum KeychainError: Error, Equatable {
    case status(OSStatus)
    case accessControl
}

/// Generic-password items for this app. Every item is this-device-only and never syncs to iCloud:
/// key material must not leave the device through a backup. On the Mac they live in the data
/// protection keychain under the Mac app's own access group, so the Mac never shares the phone's keys. Each network has its own service
/// (IonStorage), so a mainnet item can never be read as a testnet one or the other way round.
enum Keychain {
    /// The service of the process's network. `service:` parameters exist for the isolation tests.
    static var service: String { IonStorage.current.keychainService }

    static func set(_ data: Data, account: String, accessControl: SecAccessControl? = nil, service: String = Keychain.service) throws {
        delete(account, service: service)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: data,
        ].merging(platform) { $1 }
        if let accessControl {
            query[kSecAttrAccessControl as String] = accessControl
        } else {
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    /// Reads an item. `context` carries an authentication the caller already evaluated, so an item
    /// with an access control does not prompt a second time.
    static func get(_ account: String, context: LAContext? = nil, service: String = Keychain.service) throws -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ].merging(platform) { $1 }
        if let context { query[kSecUseAuthenticationContext as String] = context }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        return result as? Data
    }

    static func delete(_ account: String, service: String = Keychain.service) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ].merging(platform) { $1 }
        SecItemDelete(query as CFDictionary)
    }

    /// Keys every query carries on this platform. The Mac uses the data protection keychain (the
    /// iOS one), not the login keychain: only it honours access control and access groups.
    private static var platform: [String: Any] {
        #if os(macOS)
        [kSecUseDataProtectionKeychain as String: true]
        #else
        [:]
        #endif
    }
}
