import Foundation

/// Arcium's Rescue permutation and Rescue-Prime hash over GF(2^255 - 19).
///
/// Port of watcher/src/rescue.rs, itself a port of arcis-compiler 0.16.0 and @arcium-hq/client
/// 0.16.0. IonTests/Vectors/rescue_ts.json (from that client) pins every output.
enum Rescue {
    /// Block size of the cipher (`RESCUE_KEY_COUNT` in arcis).
    static let block = 5
    private static let hashWidth = 12
    private static let hashRate = 7
    private static let hashCapacity = 5
    /// Rounds from the reference formula: 10 for the m = 5 cipher, 8 for the m = 12 hash.
    private static let cipherRounds = 10
    private static let hashRounds = 8
    /// alpha^-1 mod (p - 1) for alpha = 5, little-endian limbs of
    /// 0x4ccc...ccc1.
    private static let alphaInverse: [UInt64] = [
        0xCCCC_CCCC_CCCC_CCC1, 0xCCCC_CCCC_CCCC_CCCC, 0xCCCC_CCCC_CCCC_CCCC, 0x4CCC_CCCC_CCCC_CCCC,
    ]
    private static let pDecimal = "57896044618658097711785492504343953926634992332820282019728792003956564819949"

    enum Mode { case cipher, hash }

    struct Constants: Sendable {
        let mds: [[Fe]]
        let roundConstants: [[Fe]]
    }

    static func powAlpha(_ x: Fe) -> Fe {
        let x2 = x.squared
        return x2.squared * x
    }

    static func powAlphaInverse(_ x: Fe) -> Fe { x.pow(alphaInverse) }

    /// Cauchy MDS matrix: M[i][j] = 1 / (i + j) for i, j in 1...m.
    private static func cauchy(_ m: Int) -> [[Fe]] {
        (1...m).map { i in (1...m).map { j in Fe(UInt128(i + j)).inverse } }
    }

    private static func matVec(_ mat: [[Fe]], _ v: [Fe]) -> [Fe] {
        mat.map { row in zip(row, v).reduce(Fe.zero) { $0 + $1.0 * $1.1 } }
    }

    private static func add(_ a: [Fe], _ b: [Fe]) -> [Fe] { zip(a, b).map { $0 + $1 } }

    /// Determinant by Gaussian elimination, only for the reference's resample check.
    private static func determinant(_ input: [[Fe]]) -> Fe {
        var a = input
        let n = a.count
        var d = Fe.one
        for c in 0..<n {
            guard let p = (c..<n).first(where: { a[$0][c] != .zero }) else { return .zero }
            if p != c {
                a.swapAt(p, c)
                d = -d
            }
            d = d * a[c][c]
            let inv = a[c][c].inverse
            for r in (c + 1)..<n {
                let f = a[r][c] * inv
                for k in c..<n { a[r][k] = a[r][k] - a[c][k] * f }
            }
        }
        return d
    }

    /// Every intermediate state of the permutation. Cipher mode raises even rounds to alpha^-1 and
    /// odd rounds to alpha; hash mode the reverse.
    static func permutationStates(_ mode: Mode, mds: [[Fe]], keys: [[Fe]], state: [Fe]) -> [[Fe]] {
        var states = [add(state, keys[0])]
        for r in 0..<(keys.count - 1) {
            let inverse = (mode == .cipher) == (r % 2 == 0)
            let s = states[r].map { inverse ? powAlphaInverse($0) : powAlpha($0) }
            states.append(add(matVec(mds, s), keys[r + 1]))
        }
        return states
    }

    static func permute(_ mode: Mode, mds: [[Fe]], keys: [[Fe]], state: [Fe]) -> [Fe] {
        permutationStates(mode, mds: mds, keys: keys, state: state).last!
    }

    /// 48 bytes of SHAKE256 per element (ceil(255 / 8) + 16), as the reference reads them.
    private static func element(_ xof: inout Shake256) -> Fe {
        Fe(reducingLE48: xof.read(48))
    }

    /// Cipher round constants: an invertible matrix M, an initial vector c0 and an affine term b,
    /// then c_{r+1} = M c_r + b for 2 * rounds steps.
    static let cipherConstants: Constants = {
        let m = block
        var xof = Shake256(Data("encrypt everything, compute anything".utf8))
        func matrix() -> [[Fe]] { (0..<m).map { _ in (0..<m).map { _ in element(&xof) } } }
        var mat = matrix()
        let initial = (0..<m).map { _ in element(&xof) }
        let affine = (0..<m).map { _ in element(&xof) }
        while determinant(mat) == .zero { mat = matrix() }
        var consts = [initial]
        for r in 0..<(2 * cipherRounds) { consts.append(add(matVec(mat, consts[r]), affine)) }
        return Constants(mds: cauchy(m), roundConstants: consts)
    }()

    /// Hash round constants: a zero vector, then 2 * rounds vectors straight from SHAKE256.
    static let hashConstants: Constants = {
        let m = hashWidth
        var xof = Shake256(Data("Rescue-XLIX(\(pDecimal),\(m),\(hashCapacity),256)".utf8))
        var consts = [[Fe](repeating: .zero, count: m)]
        for _ in 0..<(2 * hashRounds) { consts.append((0..<m).map { _ in element(&xof) }) }
        return Constants(mds: cauchy(m), roundConstants: consts)
    }()

    /// Rescue-Prime hash, rate 7, capacity 5, output truncated to 5 elements (the reference's
    /// `RescuePrimeHash::digest`).
    static func primeHash(_ message: [Fe]) -> [Fe] {
        let c = hashConstants
        var msg = message + [.one]
        while msg.count % hashRate != 0 { msg.append(.zero) }
        var state = [Fe](repeating: .zero, count: hashWidth)
        for start in stride(from: 0, to: msg.count, by: hashRate) {
            for i in 0..<hashRate { state[i] = state[i] + msg[start + i] }
            state = permute(.hash, mds: c.mds, keys: c.roundConstants, state: state)
        }
        return Array(state[0..<block])
    }
}

/// Rescue in CTR mode for one shared secret. Element j of a message uses counter block j / 5,
/// the permutation of [nonce, j / 5, 0, 0, 0], at offset j % 5; c = m + keystream (mod p).
struct RescueCipher: Sendable {
    private let roundKeys: [[Fe]]

    /// key = RescuePrimeHash([1, Z, 5]) where Z is the X25519 shared secret read little-endian
    /// (NIST SP 800-56C option 1, counter 1, FixedInfo = L = 5).
    init(sharedSecret: Data) {
        let z = Fe(reducingLE: sharedSecret)
        self.init(key: Rescue.primeHash([.one, z, Fe(UInt128(Rescue.block))]))
    }

    init(key: [Fe]) {
        let c = Rescue.cipherConstants
        roundKeys = Rescue.permutationStates(.cipher, mds: c.mds, keys: c.roundConstants, state: key)
    }

    /// The first key-schedule state minus c0 is the key itself; exposed for the vectors.
    var key: [Fe] { zip(roundKeys[0], Rescue.cipherConstants.roundConstants[0]).map { $0 - $1 } }

    /// Keystream for positions start..<start + count.
    private func keystream(nonce: UInt128, start: Int, count: Int) -> [Fe] {
        let mds = Rescue.cipherConstants.mds
        var out = [Fe]()
        out.reserveCapacity(count)
        var cached: (block: Int, values: [Fe])?
        for pos in start..<(start + count) {
            let block = pos / Rescue.block
            if cached?.block != block {
                let counter = [Fe(nonce), Fe(UInt128(block)), .zero, .zero, .zero]
                cached = (block, Rescue.permute(.cipher, mds: mds, keys: roundKeys, state: counter))
            }
            out.append(cached!.values[pos % Rescue.block])
        }
        return out
    }

    func encrypt(_ plaintext: [Fe], nonce: UInt128) -> [Fe] {
        zip(plaintext, keystream(nonce: nonce, start: 0, count: plaintext.count)).map { $0 + $1 }
    }

    /// Decrypts elements that sat at positions start... of a longer output (stop k of a resealed
    /// 10-element output holds positions 2k and 2k + 1).
    func decrypt(_ ciphertext: [Fe], nonce: UInt128, start: Int = 0) -> [Fe] {
        zip(ciphertext, keystream(nonce: nonce, start: start, count: ciphertext.count)).map { $0 - $1 }
    }
}
