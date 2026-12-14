import Foundation

/// A Solana v0 transaction message, parsed far enough to check what a signature would authorize.
struct SolanaMessage {
    struct Instruction { let programIndex: Int; let accounts: [Int]; let data: Data }

    let requiredSignatures: Int
    let staticKeys: [Data]
    let instructions: [Instruction]

    enum ParseError: Error { case truncated, notV0, badIndex }

    init(_ raw: Data) throws {
        var r = Reader(bytes: [UInt8](raw))
        guard try r.u8() == 0x80 else { throw ParseError.notV0 }
        requiredSignatures = Int(try r.u8())
        _ = try r.u8()
        _ = try r.u8()
        staticKeys = try (0..<r.compact()).map { _ in try r.take(32) }
        _ = try r.take(32)
        var list: [Instruction] = []
        for _ in 0..<(try r.compact()) {
            let program = Int(try r.u8())
            let accounts = try (0..<r.compact()).map { _ in Int(try r.u8()) }
            let data = try r.take(r.compact())
            guard program < staticKeys.count else { throw ParseError.badIndex }
            list.append(Instruction(programIndex: program, accounts: accounts, data: data))
        }
        instructions = list
        for _ in 0..<(try r.compact()) {
            _ = try r.take(32)
            _ = try r.take(r.compact())
            _ = try r.take(r.compact())
        }
        guard r.atEnd else { throw ParseError.truncated }
    }

    private struct Reader {
        let bytes: [UInt8]
        var at = 0
        var atEnd: Bool { at == bytes.count }
        mutating func u8() throws -> UInt8 {
            guard at < bytes.count else { throw ParseError.truncated }
            defer { at += 1 }
            return bytes[at]
        }
        mutating func take(_ n: Int) throws -> Data {
            guard n >= 0, at + n <= bytes.count else { throw ParseError.truncated }
            defer { at += n }
            return Data(bytes[at..<at + n])
        }
        /// compact-u16 (shortvec).
        mutating func compact() throws -> Int {
            var value = 0
            for shift in stride(from: 0, through: 14, by: 7) {
                let b = try u8()
                value |= Int(b & 0x7f) << shift
                if b & 0x80 == 0 { return value }
            }
            throw ParseError.truncated
        }
    }
}

/// What the phone requires before it signs a Shield transaction the relayer built.
struct ShieldTxExpectation {
    /// Anchor discriminator of the one Shield instruction allowed.
    let discriminator: [UInt8]
    /// Total instruction data length.
    let dataLength: Int
    /// Byte ranges of the instruction data the phone chose itself, with their exact value.
    let fixed: [(offset: Int, bytes: Data)]
    /// Instruction account positions that must resolve to these static keys.
    var accounts: [(position: Int, key: Data)] = []
}

enum ShieldTxCheck {
    struct Refused: Error, LocalizedError {
        let reason: String
        var errorDescription: String? { "Ion refused to sign: \(reason)" }
    }

    /// `program` is the Shield program the one instruction must call; the app passes its live
    /// deployment's id.
    static func verify(_ raw: Data, signer: Data, expect: ShieldTxExpectation,
                       program: String = NetworkProfile.current.shield.programId) throws {
        let msg: SolanaMessage
        do { msg = try SolanaMessage(raw) } catch { throw Refused(reason: "the transaction could not be read.") }
        guard let signerIndex = msg.staticKeys.firstIndex(of: signer), signerIndex > 0, signerIndex < msg.requiredSignatures else {
            throw Refused(reason: "this \(ThisDevice.name)'s key is not a co-signer, or would pay the fees.")
        }
        let shield = try Base58.decode(program)
        let budget = try Base58.decode(IonConfig.Solana.computeBudgetProgram)
        var found: SolanaMessage.Instruction?
        for ix in msg.instructions {
            let program = msg.staticKeys[ix.programIndex]
            if program == budget { continue }
            guard program == shield, found == nil else { throw Refused(reason: "it calls a program other than Ion Shield.") }
            found = ix
        }
        guard let ix = found else { throw Refused(reason: "it has no Ion Shield instruction.") }
        let data = [UInt8](ix.data)
        guard data.count == expect.dataLength, Array(data.prefix(8)) == expect.discriminator else {
            throw Refused(reason: "it is not the action you asked for.")
        }
        for (offset, bytes) in expect.fixed where Data(data[offset..<offset + bytes.count]) != bytes {
            throw Refused(reason: "its amounts or addresses differ from what you asked for.")
        }
        for (position, key) in expect.accounts {
            guard position < ix.accounts.count, ix.accounts[position] < msg.staticKeys.count,
                  msg.staticKeys[ix.accounts[position]] == key else {
                throw Refused(reason: "it sends the money to an address you did not choose.")
            }
        }
    }
}

/// Little-endian Borsh pieces for expectations.
enum Borsh {
    static func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func u64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func u128(_ v: UInt128) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
