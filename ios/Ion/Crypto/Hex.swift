import Foundation

enum HexError: Error, Equatable {
    case invalid(String)
}

extension Data {
    /// Lowercase hex with a 0x prefix.
    var hex0x: String { "0x" + hexString }

    var hexString: String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(count * 2)
        for byte in self {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Parses hex with or without a 0x prefix. Odd length or a non-hex character throws.
    init(hex: String) throws {
        var s = Substring(hex)
        if s.hasPrefix("0x") || s.hasPrefix("0X") { s = s.dropFirst(2) }
        guard s.count % 2 == 0 else { throw HexError.invalid(hex) }
        var bytes = [UInt8]()
        bytes.reserveCapacity(s.count / 2)
        var index = s.startIndex
        while index < s.endIndex {
            let next = s.index(index, offsetBy: 2)
            guard let byte = UInt8(s[index..<next], radix: 16) else { throw HexError.invalid(hex) }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

extension FixedWidthInteger {
    /// Big-endian bytes, the width of the type.
    var bigEndianBytes: Data {
        withUnsafeBytes(of: self.bigEndian) { Data($0) }
    }
}
