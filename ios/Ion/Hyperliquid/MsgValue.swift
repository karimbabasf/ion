import Foundation

/// One value tree for both halves of a Hyperliquid action: the msgpack bytes that get hashed and
/// signed, and the JSON that gets posted. Building both from the same tree means the posted action
/// cannot drift from the signed one.
///
/// msgpack rules that decide the hash (all match Python's `msgpack.packb`, which the venue uses):
/// 1. Shortest encoding only: 127 is one byte, 128 is two.
/// 2. Map keys keep insertion order. Sorting them silently changes the hash.
/// 3. Strings of 32 to 255 bytes use str8 (0xd9), as msgpack-python does since 1.0.
/// 4. A string's length is its UTF-8 byte count.
/// Numbers that carry a decimal (prices, sizes) travel as strings, so there is no float case.
indirect enum MsgValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([MsgValue])
    case map([Entry])

    struct Entry: Equatable, Sendable {
        let key: String
        let value: MsgValue
    }

    /// An ordered map from a literal: `.object(["type": .string("order"), ...])`.
    static func object(_ pairs: KeyValuePairs<String, MsgValue>) -> MsgValue {
        .map(pairs.map { Entry(key: $0.key, value: $0.value) })
    }

    subscript(key: String) -> MsgValue? {
        guard case .map(let entries) = self else { return nil }
        return entries.first { $0.key == key }?.value
    }

    // MARK: msgpack

    var msgpack: Data {
        var out = Data()
        Self.pack(self, into: &out)
        return out
    }

    private static func pack(_ value: MsgValue, into out: inout Data) {
        switch value {
        case .null:
            out.append(0xc0)
        case .bool(let b):
            out.append(b ? 0xc3 : 0xc2)
        case .int(let n):
            packInt(n, into: &out)
        case .string(let s):
            let bytes = Data(s.utf8)
            let n = bytes.count
            if n < 32 {
                out.append(0xa0 | UInt8(n))
            } else if n <= 0xff {
                out.append(0xd9); out.append(UInt8(n))
            } else if n <= 0xffff {
                out.append(0xda); out.append(UInt16(n).bigEndianBytes)
            } else {
                out.append(0xdb); out.append(UInt32(n).bigEndianBytes)
            }
            out.append(bytes)
        case .array(let items):
            header(items.count, fix: 0x90, tag16: 0xdc, tag32: 0xdd, into: &out)
            for item in items { pack(item, into: &out) }
        case .map(let entries):
            header(entries.count, fix: 0x80, tag16: 0xde, tag32: 0xdf, into: &out)
            for entry in entries {
                pack(.string(entry.key), into: &out)
                pack(entry.value, into: &out)
            }
        }
    }

    private static func header(_ count: Int, fix: UInt8, tag16: UInt8, tag32: UInt8, into out: inout Data) {
        if count < 16 {
            out.append(fix | UInt8(count))
        } else if count <= 0xffff {
            out.append(tag16); out.append(UInt16(count).bigEndianBytes)
        } else {
            out.append(tag32); out.append(UInt32(count).bigEndianBytes)
        }
    }

    private static func packInt(_ n: Int64, into out: inout Data) {
        if n >= 0 {
            let u = UInt64(n)
            if u < 0x80 { out.append(UInt8(u)) }
            else if u <= 0xff { out.append(0xcc); out.append(UInt8(u)) }
            else if u <= 0xffff { out.append(0xcd); out.append(UInt16(u).bigEndianBytes) }
            else if u <= 0xffff_ffff { out.append(0xce); out.append(UInt32(u).bigEndianBytes) }
            else { out.append(0xcf); out.append(u.bigEndianBytes) }
        } else {
            if n >= -32 { out.append(UInt8(bitPattern: Int8(n))) }
            else if n >= -0x80 { out.append(0xd0); out.append(UInt8(bitPattern: Int8(n))) }
            else if n >= -0x8000 { out.append(0xd1); out.append(Int16(n).bigEndianBytes) }
            else if n >= -0x8000_0000 { out.append(0xd2); out.append(Int32(n).bigEndianBytes) }
            else { out.append(0xd3); out.append(n.bigEndianBytes) }
        }
    }

    // MARK: JSON

    var json: Data { Data(jsonString.utf8) }

    var jsonString: String {
        var out = ""
        Self.writeJSON(self, into: &out)
        return out
    }

    private static func writeJSON(_ value: MsgValue, into out: inout String) {
        switch value {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let n): out += String(n)
        case .string(let s): writeJSONString(s, into: &out)
        case .array(let items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                writeJSON(item, into: &out)
            }
            out += "]"
        case .map(let entries):
            out += "{"
            for (i, entry) in entries.enumerated() {
                if i > 0 { out += "," }
                writeJSONString(entry.key, into: &out)
                out += ":"
                writeJSON(entry.value, into: &out)
            }
            out += "}"
        }
    }

    private static func writeJSONString(_ s: String, into out: inout String) {
        out += "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }
}

extension MsgValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
}
