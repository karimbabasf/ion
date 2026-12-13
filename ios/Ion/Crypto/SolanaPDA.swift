import CryptoKit
import Foundation

enum SolanaPDAError: Error, Equatable {
    case badLength, seedTooLong, noViableBump
}

/// Program-derived addresses, matching @solana/web3.js 1.99 `PublicKey.isOnCurve` and
/// `findProgramAddressSync`, so the phone can check the accounts in a transaction before signing.
enum SolanaPDA {
    /// d = -121665 / 121666 of edwards25519.
    private static let d = -Fe(UInt128(121_665)) * Fe(UInt128(121_666)).inverse
    /// (p - 1) / 2, the Euler criterion exponent, little-endian limbs.
    private static let halfPMinus1: [UInt64] = [0xFFFF_FFFF_FFFF_FFF6, .max, .max, 0x3FFF_FFFF_FFFF_FFFF]

    /// True when the 32 bytes decompress to an edwards25519 point under RFC 8032 rules, as noble's
    /// `ExtendedPoint.fromHex` (zip215 off) does: y below p, x^2 = (y^2 - 1) / (d y^2 + 1) a square,
    /// and no sign bit on x = 0.
    static func isOnCurve(_ key: Data) -> Bool {
        guard key.count == 32 else { return false }
        var yBytes = key
        let signBit = yBytes[yBytes.startIndex + 31] & 0x80 != 0
        yBytes[yBytes.startIndex + 31] &= 0x7F
        guard let y = Fe(canonicalLE: yBytes) else { return false }
        let y2 = y.squared
        let u = y2 - .one
        // d y^2 + 1 is never zero: -1/d is not a square mod p.
        let v = d * y2 + .one
        if u == .zero { return !signBit }
        return (u * v.inverse).pow(halfPMinus1) == .one
    }

    /// The first bump from 255 down to 1 whose address falls off the curve.
    static func find(seeds: [Data], programId: Data) throws -> (address: Data, bump: UInt8) {
        guard programId.count == 32 else { throw SolanaPDAError.badLength }
        guard seeds.allSatisfy({ $0.count <= 32 }) else { throw SolanaPDAError.seedTooLong }
        for bump in stride(from: UInt8(255), to: 0, by: -1) {
            var hasher = SHA256()
            for seed in seeds { hasher.update(data: seed) }
            hasher.update(data: Data([bump]))
            hasher.update(data: programId)
            hasher.update(data: Data("ProgramDerivedAddress".utf8))
            let address = Data(hasher.finalize())
            if !isOnCurve(address) { return (address, bump) }
        }
        throw SolanaPDAError.noViableBump
    }
}
