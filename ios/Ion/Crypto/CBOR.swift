import Foundation

/// The CBOR (RFC 8949) subset Nitro attestation documents use, including indefinite-length items.
/// Mirrors `cborDecode` in watcher/verify/attestation.ts: floats are refused, duplicate map keys
/// and trailing bytes are errors.
indirect enum CBOR: Hashable, Sendable {
    case unsigned(UInt64)
    /// -1 - n.
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([CBOR: CBOR])
    case tagged(UInt64, CBOR)
    case bool(Bool)
    case null
    case undefined

    struct DecodeError: Error, Equatable {
        let reason: String
    }

    static func decode(_ data: Data) throws -> CBOR {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.item(depth: 0)
        guard reader.at == reader.bytes.count else { throw DecodeError(reason: "trailing bytes") }
        return value
    }

    subscript(key: String) -> CBOR? {
        if case .map(let m) = self { return m[.text(key)] }
        return nil
    }

    var data: Data? {
        if case .bytes(let d) = self { return d }
        return nil
    }

    var int: Int? {
        switch self {
        case .unsigned(let n): return n <= UInt64(Int.max) ? Int(n) : nil
        case .negative(let n): return n < UInt64(Int.max) ? -1 - Int(n) : nil
        default: return nil
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        mutating func need(_ n: Int) throws {
            guard n >= 0, at + n <= bytes.count else { throw DecodeError(reason: "truncated") }
        }

        mutating func uint(_ info: UInt8) throws -> UInt64 {
            if info < 24 { return UInt64(info) }
            let width: Int
            switch info {
            case 24: width = 1
            case 25: width = 2
            case 26: width = 4
            case 27: width = 8
            default: throw DecodeError(reason: "unsupported length encoding \(info)")
            }
            try need(width)
            var v: UInt64 = 0
            for i in 0..<width { v = v << 8 | UInt64(bytes[at + i]) }
            at += width
            return v
        }

        mutating func length(_ info: UInt8) throws -> Int {
            let n = try uint(info)
            guard n <= UInt64(bytes.count) else { throw DecodeError(reason: "truncated") }
            return Int(n)
        }

        /// True (and consumes it) when the next byte is the indefinite-length break.
        mutating func atBreak() throws -> Bool {
            try need(1)
            if bytes[at] == 0xFF {
                at += 1
                return true
            }
            return false
        }

        mutating func item(depth: Int) throws -> CBOR {
            guard depth <= 16 else { throw DecodeError(reason: "nested too deep") }
            try need(1)
            let b = bytes[at]
            at += 1
            let major = b >> 5, info = b & 31
            switch major {
            case 0:
                return .unsigned(try uint(info))
            case 1:
                return .negative(try uint(info))
            case 2, 3:
                var raw = Data()
                if info == 31 {
                    // Definite chunks of the same major type until the break byte.
                    while try !atBreak() {
                        switch try item(depth: depth + 1) {
                        case .bytes(let c) where major == 2: raw.append(c)
                        case .text(let c) where major == 3: raw.append(Data(c.utf8))
                        default: throw DecodeError(reason: "bad string chunk")
                        }
                    }
                } else {
                    let n = try length(info)
                    try need(n)
                    raw = Data(bytes[at..<(at + n)])
                    at += n
                }
                if major == 2 { return .bytes(raw) }
                guard let s = String(data: raw, encoding: .utf8) else { throw DecodeError(reason: "invalid UTF-8") }
                return .text(s)
            case 4:
                var out = [CBOR]()
                if info == 31 {
                    while try !atBreak() { out.append(try item(depth: depth + 1)) }
                } else {
                    for _ in 0..<(try length(info)) { out.append(try item(depth: depth + 1)) }
                }
                return .array(out)
            case 5:
                var out = [CBOR: CBOR]()
                func entry() throws {
                    let k = try item(depth: depth + 1)
                    guard out[k] == nil else { throw DecodeError(reason: "duplicate map key") }
                    out[k] = try item(depth: depth + 1)
                }
                if info == 31 {
                    while try !atBreak() { try entry() }
                } else {
                    for _ in 0..<(try length(info)) { try entry() }
                }
                return .map(out)
            case 6:
                return .tagged(try uint(info), try item(depth: depth + 1))
            default:
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22: return .null
                case 23: return .undefined
                default: throw DecodeError(reason: "unsupported simple value \(info)")
                }
            }
        }
    }
}
