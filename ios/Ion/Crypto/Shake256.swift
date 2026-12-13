import Foundation

/// SHAKE256 (FIPS 202) on Keccak256's Keccak-f[1600]. Rescue samples its round constants from it.
struct Shake256 {
    private var state: [UInt64]
    private var offset = 0

    init(_ input: Data) {
        state = Keccak256.absorb(input, pad: 0x1F)
    }

    mutating func read(_ count: Int) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(count)
        while out.count < count {
            if offset == Keccak256.rate {
                Keccak256.permute(&state)
                offset = 0
            }
            out.append(UInt8(truncatingIfNeeded: state[offset / 8] >> (8 * UInt64(offset % 8))))
            offset += 1
        }
        return out
    }
}
