import Foundation

/// Hyperliquid's two signing schemes. They share an endpoint and nothing else.
///
/// L1 actions (orders, cancels, leverage): msgpack the action, append the nonce and a vault marker,
/// keccak it, then sign a "phantom agent" {source, connectionId} as EIP-712 under the domain
/// "Exchange", chain id 1337. The fast key signs these.
///
/// User-signed actions (approveAgent, withdrawals): plain EIP-712 over the action's own fields under
/// the domain "HyperliquidSignTransaction". Only the vault key signs these.
///
/// The venue reports any mistake here as "User or API Wallet 0x... does not exist" with a garbage
/// address, so every rule is pinned by the SDK vectors in HLSignerTests.
enum HLSigner {
    static let zeroAddress = Data(count: 20)

    static let exchangeDomain = EIP712.Domain(
        name: "Exchange", version: "1", chainId: 1337, verifyingContract: zeroAddress)

    /// The domain of user-signed actions: the venue's declared `signatureChainId`.
    static func userSignedDomain(_ venue: HLNetwork) -> EIP712.Domain {
        EIP712.Domain(name: "HyperliquidSignTransaction", version: "1", chainId: venue.signatureChainId, verifyingContract: zeroAddress)
    }

    /// keccak(msgpack(action) || nonce (8 bytes BE) || 0x00 or 0x01 vault || [0x00 expiresAfter]).
    static func actionHash(_ action: MsgValue, nonce: Int64, vaultAddress: String? = nil, expiresAfter: Int64? = nil) throws -> Data {
        var data = action.msgpack
        data.append(UInt64(nonce).bigEndianBytes)
        if let vaultAddress {
            data.append(0x01)
            data.append(try Data(hex: vaultAddress.lowercased()))
        } else {
            data.append(0x00)
        }
        if let expiresAfter {
            data.append(0x00)
            data.append(UInt64(expiresAfter).bigEndianBytes)
        }
        return Keccak256.hash(data)
    }

    static func l1Digest(_ action: MsgValue, nonce: Int64, source: String, vaultAddress: String? = nil) throws -> Data {
        let connectionId = try actionHash(action, nonce: nonce, vaultAddress: vaultAddress)
        return EIP712.digest(domain: exchangeDomain, primaryType: "Agent", fields: [
            .init("source", "string", .string(source)),
            .init("connectionId", "bytes32", .bytes32(connectionId)),
        ])
    }

    /// Signs an L1 action for `venue`. The app always signs for the process's network; tests pass
    /// both venues to replay the SDK's testnet and mainnet columns.
    static func signL1(_ action: MsgValue, nonce: Int64, key: SecpKey, venue: HLNetwork = .current, vaultAddress: String? = nil) throws -> EVMSignature {
        try key.sign(digest: l1Digest(action, nonce: nonce, source: venue.source, vaultAddress: vaultAddress))
    }

    static func approveAgentDigest(agentAddress: String, agentName: String, nonce: Int64, venue: HLNetwork = .current) throws -> Data {
        // agentAddress is typed `address` here (the SDK's table), unlike usdSend's `string`.
        EIP712.digest(domain: userSignedDomain(venue), primaryType: "HyperliquidTransaction:ApproveAgent", fields: [
            .init("hyperliquidChain", "string", .string(venue.chain)),
            .init("agentAddress", "address", .address(try Data(hex: agentAddress.lowercased()))),
            .init("agentName", "string", .string(agentName)),
            .init("nonce", "uint64", .uint(UInt64(nonce))),
        ])
    }

    static func signApproveAgent(agentAddress: String, agentName: String, nonce: Int64, vaultKey: SecpKey, venue: HLNetwork = .current) throws -> EVMSignature {
        try vaultKey.sign(digest: approveAgentDigest(agentAddress: agentAddress, agentName: agentName, nonce: nonce, venue: venue))
    }

    static func usdSendDigest(destination: String, amount: String, time: Int64, venue: HLNetwork = .current) -> Data {
        EIP712.digest(domain: userSignedDomain(venue), primaryType: "HyperliquidTransaction:UsdSend", fields: [
            .init("hyperliquidChain", "string", .string(venue.chain)),
            .init("destination", "string", .string(destination.lowercased())),
            .init("amount", "string", .string(amount)),
            .init("time", "uint64", .uint(UInt64(time))),
        ])
    }
}
