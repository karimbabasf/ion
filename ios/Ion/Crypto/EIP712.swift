import Foundation

/// The slice of EIP-712 that Hyperliquid needs: flat structs of string, address, uint, bytes32 and
/// bool fields. No nested structs or arrays, because no Hyperliquid typed message carries one, and
/// an untested encoding in the signing path is a liability.
enum EIP712 {
    enum Value: Sendable {
        case string(String)
        /// 20 bytes.
        case address(Data)
        case uint(UInt64)
        case bytes32(Data)
        case bool(Bool)
    }

    struct Field: Sendable {
        let name: String
        let type: String
        let value: Value

        init(_ name: String, _ type: String, _ value: Value) {
            self.name = name
            self.type = type
            self.value = value
        }
    }

    struct Domain: Sendable {
        let name: String
        let version: String
        let chainId: UInt64
        let verifyingContract: Data

        var separator: Data {
            EIP712.hashStruct("EIP712Domain", [
                Field("name", "string", .string(name)),
                Field("version", "string", .string(version)),
                Field("chainId", "uint256", .uint(chainId)),
                Field("verifyingContract", "address", .address(verifyingContract)),
            ])
        }
    }

    /// `Name(type1 name1,type2 name2)`. Field order is part of the hash.
    static func encodeType(_ primaryType: String, _ fields: [Field]) -> String {
        primaryType + "(" + fields.map { "\($0.type) \($0.name)" }.joined(separator: ",") + ")"
    }

    static func hashStruct(_ primaryType: String, _ fields: [Field]) -> Data {
        var encoded = Keccak256.hash(Data(encodeType(primaryType, fields).utf8))
        for field in fields { encoded.append(encode(field.value)) }
        return Keccak256.hash(encoded)
    }

    /// keccak(0x19 0x01 || domainSeparator || hashStruct(message)): the 32 bytes that get signed.
    static func digest(domain: Domain, primaryType: String, fields: [Field]) -> Data {
        var data = Data([0x19, 0x01])
        data.append(domain.separator)
        data.append(hashStruct(primaryType, fields))
        return Keccak256.hash(data)
    }

    private static func encode(_ value: Value) -> Data {
        switch value {
        case .string(let s):
            return Keccak256.hash(Data(s.utf8))
        case .address(let a):
            precondition(a.count == 20, "address must be 20 bytes")
            return Data(count: 12) + a
        case .uint(let n):
            return Data(count: 24) + n.bigEndianBytes
        case .bytes32(let b):
            precondition(b.count == 32, "bytes32 must be 32 bytes")
            return b
        case .bool(let b):
            return Data(count: 31) + Data([b ? 1 : 0])
        }
    }
}
