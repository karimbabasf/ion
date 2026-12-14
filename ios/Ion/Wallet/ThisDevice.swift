import Foundation
import LocalAuthentication

/// What this device is called in copy and how it checks it is you: the phone says Face ID and
/// passcode, the Mac Touch ID and login password. Shared copy names the device through here, so
/// the phone's words stay exactly as they were.
enum ThisDevice {
    #if os(macOS)
    static let name = "Mac"
    static let biometry = "Touch ID"
    static let secret = "login password"
    /// Where the wallet sits on screen, for "approve your trading key ... first".
    static let walletPlace = "in Wallet"
    static let tap = "click"
    #else
    static let name = "phone"
    static let biometry = "Face ID"
    static let secret = "passcode"
    static let walletPlace = "on the Wallet tab"
    static let tap = "tap"
    #endif

    /// True when biometry is enrolled and usable right now. A Mac without Touch ID (a desktop with
    /// a plain keyboard, or a closed lid) reads false.
    static var hasBiometry: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }
}
