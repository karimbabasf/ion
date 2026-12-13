import Foundation

enum Base58Error: Error, Equatable {
    case invalidCharacter(Character)
}

/// Base58 with the Bitcoin alphabet, as Solana writes addresses and signatures. Each leading zero
/// byte is a leading "1".
enum Base58 {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)
    private static let index: [UInt8: Int] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, $0) })

    static func encode(_ d: Data) -> String {
        let zeros = d.prefix(while: { $0 == 0 }).count
        // Base-58 digits, least significant first.
        var digits = [UInt8]()
        for byte in d.dropFirst(zeros) {
            var carry = Int(byte)
            for i in digits.indices {
                carry += Int(digits[i]) << 8
                digits[i] = UInt8(carry % 58)
                carry /= 58
            }
            while carry > 0 {
                digits.append(UInt8(carry % 58))
                carry /= 58
            }
        }
        let chars = [UInt8](repeating: alphabet[0], count: zeros) + digits.reversed().map { alphabet[Int($0)] }
        return String(decoding: chars, as: UTF8.self)
    }

    static func decode(_ s: String) throws -> Data {
        let zeros = s.utf8.prefix(while: { $0 == alphabet[0] }).count
        // Bytes, least significant first.
        var bytes = [UInt8]()
        for ch in s.utf8.dropFirst(zeros) {
            guard let value = index[ch] else { throw Base58Error.invalidCharacter(Character(Unicode.Scalar(ch))) }
            var carry = value
            for i in bytes.indices {
                carry += Int(bytes[i]) * 58
                bytes[i] = UInt8(carry & 0xFF)
                carry >>= 8
            }
            while carry > 0 {
                bytes.append(UInt8(carry & 0xFF))
                carry >>= 8
            }
        }
        return Data(repeating: 0, count: zeros) + Data(bytes.reversed())
    }
}
