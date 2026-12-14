import Foundation
import LocalAuthentication

enum DeviceAuthError: Error, LocalizedError {
    case cancelled
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: "Cancelled."
        case .unavailable(let why): why
        case .failed(let why): why
        }
    }
}

/// One fresh LAContext per call, so no authentication is ever reused: Face ID (Touch ID on the
/// Mac) on every use of the vault key, once per session for the fast key.
enum DeviceAuth {
    /// Face ID (or Touch ID) only, no passcode fallback: the vault key's Secure Enclave access
    /// control would refuse a passcode anyway.
    static func biometric(reason: String) async throws -> LAContext {
        #if os(macOS)
        // A Mac without Touch ID made its vault key under .userPresence (VaultKeyStore), so the
        // login password unlocks it there. A key made under Touch ID still needs Touch ID.
        if !ThisDevice.hasBiometry {
            if VaultKeyStore.needsBiometry {
                throw DeviceAuthError.unavailable("Touch ID is off right now, and your vault key needs it. Open the lid or connect a Touch ID keyboard.")
            }
            return try await evaluate(.deviceOwnerAuthentication, reason: reason)
        }
        #endif
        return try await evaluate(.deviceOwnerAuthenticationWithBiometrics, reason: reason)
    }

    /// Face ID with the passcode as fallback, for unlocking the fast key once per session.
    static func owner(reason: String) async throws -> LAContext {
        try await evaluate(.deviceOwnerAuthentication, reason: reason)
    }

    private static func evaluate(_ policy: LAPolicy, reason: String) async throws -> LAContext {
        let context = LAContext()
        #if os(macOS)
        // macOS words the prompt "Ion is trying to <reason>.", so the reason starts lowercase.
        let reason = reason.prefix(1).lowercased() + reason.dropFirst()
        #endif
        context.localizedReason = reason
        context.touchIDAuthenticationAllowableReuseDuration = 0
        do {
            _ = try await context.evaluatePolicy(policy, localizedReason: reason)
            return context
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .systemCancel, .appCancel:
                throw DeviceAuthError.cancelled
            case .biometryNotEnrolled, .passcodeNotSet, .biometryNotAvailable:
                #if targetEnvironment(simulator)
                // The simulator has no Secure Enclave and usually no enrolled face or passcode.
                // Device builds never take this path: a hot wallet needs a locked phone.
                return context
                #else
                throw DeviceAuthError.unavailable("Set up \(ThisDevice.biometry) and a \(ThisDevice.secret) to use Ion.")
                #endif
            default:
                throw DeviceAuthError.failed(error.localizedDescription)
            }
        }
    }
}
