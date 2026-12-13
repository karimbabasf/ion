import Foundation

/// An element of GF(2^255 - 19), the field Arcium's Rescue cipher runs over, as four little-endian
/// 64-bit limbs, always reduced below p.
///
/// Not constant time: it only ever sees the phone's own stop values and public ciphertexts, and the
/// phone is the only party that could time it.
struct Fe: Equatable, Hashable, Sendable {
    private(set) var l0, l1, l2, l3: UInt64

    static let zero = Fe(raw: 0, 0, 0, 0)
    static let one = Fe(raw: 1, 0, 0, 0)
    private static let p: (UInt64, UInt64, UInt64, UInt64) =
        (0xFFFF_FFFF_FFFF_FFED, .max, .max, 0x7FFF_FFFF_FFFF_FFFF)
    /// p - 2, the exponent for inversion.
    private static let pMinus2: [UInt64] = [0xFFFF_FFFF_FFFF_FFEB, .max, .max, 0x7FFF_FFFF_FFFF_FFFF]

    private init(raw l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64) {
        (self.l0, self.l1, self.l2, self.l3) = (l0, l1, l2, l3)
    }

    /// Any 256-bit value, reduced mod p (2^256 - 1 < 3p, so at most two subtractions).
    init(reducing l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64) {
        var x = Fe(raw: l0, l1, l2, l3)
        while !x.isBelowP { x = x.minusP }
        self = x
    }

    init(_ value: UInt128) { self.init(raw: UInt64(truncatingIfNeeded: value), UInt64(value >> 64), 0, 0) }

    /// 32 little-endian bytes, reduced mod p.
    init(reducingLE bytes: some Collection<UInt8>) {
        let w = Fe.limbs(bytes)
        self.init(reducing: w[0], w[1], w[2], w[3])
    }

    /// A canonical 32-byte little-endian encoding, or nil when the value is not below p.
    init?(canonicalLE bytes: Data) {
        guard bytes.count == 32 else { return nil }
        let w = Fe.limbs(bytes)
        let x = Fe(raw: w[0], w[1], w[2], w[3])
        guard x.isBelowP else { return nil }
        self = x
    }

    /// A 48-byte little-endian integer mod p, the way the reference samples round constants:
    /// lo + hi * 2^256 with 2^256 = 38 (mod p).
    init(reducingLE48 bytes: [UInt8]) {
        precondition(bytes.count == 48)
        let lo = Fe(reducingLE: bytes[0..<32])
        let hi = Fe(reducingLE: bytes[32..<48] + [UInt8](repeating: 0, count: 16))
        self = lo + hi * Fe(38)
    }

    var le32: Data {
        var out = Data(capacity: 32)
        for limb in [l0, l1, l2, l3] {
            for byte in 0..<8 { out.append(UInt8(truncatingIfNeeded: limb >> (8 * UInt64(byte)))) }
        }
        return out
    }

    /// The value as a UInt128, or nil when it is 2^128 or more.
    var uint128: UInt128? {
        guard l2 == 0, l3 == 0 else { return nil }
        return UInt128(l1) << 64 | UInt128(l0)
    }

    private static func limbs(_ bytes: some Collection<UInt8>) -> [UInt64] {
        var w = [UInt64](repeating: 0, count: 4)
        for (i, b) in bytes.enumerated() where i < 32 { w[i / 8] |= UInt64(b) << (8 * UInt64(i % 8)) }
        return w
    }

    private var isBelowP: Bool {
        let p = Fe.p
        if l3 != p.3 { return l3 < p.3 }
        if l2 != p.2 { return l2 < p.2 }
        if l1 != p.1 { return l1 < p.1 }
        return l0 < p.0
    }

    private var minusP: Fe {
        let p = Fe.p
        let (r0, b0) = l0.subtractingReportingOverflow(p.0)
        let (r1, b1) = Fe.sub(l1, p.1, b0)
        let (r2, b2) = Fe.sub(l2, p.2, b1)
        let (r3, _) = Fe.sub(l3, p.3, b2)
        return Fe(raw: r0, r1, r2, r3)
    }

    @inline(__always) private static func add(_ a: UInt64, _ b: UInt64, _ carry: Bool) -> (UInt64, Bool) {
        let (s, c1) = a.addingReportingOverflow(b)
        let (t, c2) = s.addingReportingOverflow(carry ? 1 : 0)
        return (t, c1 || c2)
    }

    @inline(__always) private static func sub(_ a: UInt64, _ b: UInt64, _ borrow: Bool) -> (UInt64, Bool) {
        let (s, b1) = a.subtractingReportingOverflow(b)
        let (t, b2) = s.subtractingReportingOverflow(borrow ? 1 : 0)
        return (t, b1 || b2)
    }

    static func + (a: Fe, b: Fe) -> Fe {
        // Both below p < 2^255, so the sum fits in 256 bits.
        let (r0, c0) = a.l0.addingReportingOverflow(b.l0)
        let (r1, c1) = add(a.l1, b.l1, c0)
        let (r2, c2) = add(a.l2, b.l2, c1)
        let (r3, _) = add(a.l3, b.l3, c2)
        let r = Fe(raw: r0, r1, r2, r3)
        return r.isBelowP ? r : r.minusP
    }

    static prefix func - (a: Fe) -> Fe {
        a == .zero ? .zero : Fe(raw: p.0, p.1, p.2, p.3).minusRaw(a)
    }

    static func - (a: Fe, b: Fe) -> Fe { a + -b }

    /// self - b for self >= b, no reduction.
    private func minusRaw(_ b: Fe) -> Fe {
        let (r0, b0) = l0.subtractingReportingOverflow(b.l0)
        let (r1, b1) = Fe.sub(l1, b.l1, b0)
        let (r2, b2) = Fe.sub(l2, b.l2, b1)
        let (r3, _) = Fe.sub(l3, b.l3, b2)
        return Fe(raw: r0, r1, r2, r3)
    }

    /// a * b + c + carry; the low word is returned and the high word left in carry.
    /// (2^64 - 1)^2 + 2 (2^64 - 1) = 2^128 - 1, so it cannot overflow.
    @inline(__always) private static func mac(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ carry: inout UInt64) -> UInt64 {
        var (hi, lo) = a.multipliedFullWidth(by: b)
        var o = false
        (lo, o) = lo.addingReportingOverflow(c)
        hi &+= o ? 1 : 0
        (lo, o) = lo.addingReportingOverflow(carry)
        carry = hi &+ (o ? 1 : 0)
        return lo
    }

    static func * (a: Fe, b: Fe) -> Fe {
        // Unrolled schoolbook: this runs ~20k times per Rescue block, and loops over stack arrays
        // cost several times more in Debug builds.
        var c: UInt64 = 0
        let r0 = mac(a.l0, b.l0, 0, &c)
        var r1 = mac(a.l0, b.l1, 0, &c)
        var r2 = mac(a.l0, b.l2, 0, &c)
        var r3 = mac(a.l0, b.l3, 0, &c)
        var r4 = c
        c = 0
        r1 = mac(a.l1, b.l0, r1, &c)
        r2 = mac(a.l1, b.l1, r2, &c)
        r3 = mac(a.l1, b.l2, r3, &c)
        r4 = mac(a.l1, b.l3, r4, &c)
        var r5 = c
        c = 0
        r2 = mac(a.l2, b.l0, r2, &c)
        r3 = mac(a.l2, b.l1, r3, &c)
        r4 = mac(a.l2, b.l2, r4, &c)
        r5 = mac(a.l2, b.l3, r5, &c)
        var r6 = c
        c = 0
        r3 = mac(a.l3, b.l0, r3, &c)
        r4 = mac(a.l3, b.l1, r4, &c)
        r5 = mac(a.l3, b.l2, r5, &c)
        r6 = mac(a.l3, b.l3, r6, &c)
        let r7 = c
        // hi * 2^256 + lo = hi * 38 + lo (mod p).
        c = 0
        var l0 = mac(r4, 38, r0, &c)
        var l1 = mac(r5, 38, r1, &c)
        var l2 = mac(r6, 38, r2, &c)
        var l3 = mac(r7, 38, r3, &c)
        // c < 39. Fold c * 38 in; if that carries out of the top limb, the value is now tiny and
        // one more + 38 cannot carry again.
        var o = false
        (l0, o) = l0.addingReportingOverflow(c * 38)
        if o { (l1, o) = l1.addingReportingOverflow(1) }
        if o { (l2, o) = l2.addingReportingOverflow(1) }
        if o { (l3, o) = l3.addingReportingOverflow(1) }
        if o { l0 += 38 }
        return Fe(reducing: l0, l1, l2, l3)
    }

    var squared: Fe { self * self }

    /// self^e, e as little-endian limbs: left to right with a 4-bit window.
    func pow(_ e: [UInt64]) -> Fe {
        var table = [Fe.one, self]
        for _ in 2..<16 { table.append(table[table.count - 1] * self) }
        var result = Fe.one
        for limb in e.reversed() {
            for shift in stride(from: 60, through: 0, by: -4) {
                result = result.squared.squared.squared.squared
                let nibble = Int((limb >> UInt64(shift)) & 0xF)
                if nibble != 0 { result = result * table[nibble] }
            }
        }
        return result
    }

    /// The multiplicative inverse; zero maps to zero (never used on zero here).
    var inverse: Fe { pow(Fe.pMinus2) }
}
