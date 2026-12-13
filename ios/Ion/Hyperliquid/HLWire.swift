import Foundation

enum HLWireError: Error, Equatable, LocalizedError {
    case notANumber(String)
    case sizeRoundsToZero(minimum: String)
    case belowMinimumNotional

    var errorDescription: String? {
        switch self {
        case .notANumber(let s): "\(s) is not a number."
        case .sizeRoundsToZero(let minimum): "Too small. The smallest size here is \(minimum)."
        case .belowMinimumNotional: "Hyperliquid's smallest order is $10."
        }
    }
}

/// Prices and sizes as Hyperliquid's wire wants them.
///
/// Every number is a string on the wire, and the string is hashed before it is signed, so "1.50"
/// and "1.5" are different orders. Decimal does the arithmetic so float noise never reaches a
/// signature.
enum HLWire {
    static let posix = Locale(identifier: "en_US_POSIX")
    /// Hyperliquid rejects orders under 10 USDC of notional.
    static let minimumNotional: Decimal = 10

    static func decimal(_ s: String) throws -> Decimal {
        guard let d = Decimal(string: s, locale: posix), !d.isNaN else { throw HLWireError.notANumber(s) }
        return d
    }

    /// Plain decimal text: no exponent, no trailing zeros, "0" for zero.
    static func string(_ d: Decimal) -> String {
        if d.isZero { return "0" }
        var text = NSDecimalNumber(decimal: d).description(withLocale: posix)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    static func round(_ d: Decimal, scale: Int, mode: NSDecimalNumber.RoundingMode) -> Decimal {
        var input = d
        var out = Decimal()
        NSDecimalRound(&out, &input, scale, mode)
        return out
    }

    /// The most decimals a perp price may carry: 6 minus the coin's size decimals.
    static func maxPriceDecimals(szDecimals: Int) -> Int { max(0, 6 - szDecimals) }

    /// A valid perp price near `px`: at most 5 significant figures and at most
    /// `6 - szDecimals` decimals; an integer is always valid. Direction is a bound, not a
    /// preference: a buy limit is the most it may pay, so it rounds down; a sell limit is the least
    /// it may take, so it rounds up.
    static func validPrice(_ px: Decimal, szDecimals: Int, isBuy: Bool) -> Decimal {
        precondition(px > 0, "price must be positive")
        let integerDigits = digitsBeforePoint(px)
        let bySigFigs = integerDigits > 0 ? 5 - integerDigits : 5 + leadingZerosAfterPoint(px)
        let scale = max(0, min(maxPriceDecimals(szDecimals: szDecimals), bySigFigs))
        let exact = round(px, scale: scale, mode: .plain)
        if exact == px { return px }
        return round(px, scale: scale, mode: isBuy ? .down : .up)
    }

    /// True when `px` is already on the venue's grid.
    static func isValidPrice(_ px: Decimal, szDecimals: Int) -> Bool {
        px > 0 && validPrice(px, szDecimals: szDecimals, isBuy: true) == px
    }

    /// Size floored to the coin's lot. Rounding toward zero can only make a position smaller than
    /// what was asked for, never larger.
    static func floorSize(_ sz: Decimal, szDecimals: Int) throws -> Decimal {
        let floored = round(sz, scale: szDecimals, mode: .down)
        guard floored > 0 else {
            throw HLWireError.sizeRoundsToZero(minimum: string(lot(szDecimals: szDecimals)))
        }
        return floored
    }

    static func lot(szDecimals: Int) -> Decimal {
        var d = Decimal(1)
        for _ in 0..<szDecimals { d /= 10 }
        return d
    }

    /// The limit price for a "market" order: an IOC limit at mid plus or minus slippage, on the grid.
    static func marketLimit(mid: Decimal, isBuy: Bool, slippage: Decimal, szDecimals: Int) -> Decimal {
        let raw = isBuy ? mid * (1 + slippage) : mid * (1 - slippage)
        return validPrice(raw, szDecimals: szDecimals, isBuy: isBuy)
    }

    private static func digitsBeforePoint(_ d: Decimal) -> Int {
        let whole = round(d, scale: 0, mode: .down)
        if whole.isZero { return 0 }
        return string(whole).count
    }

    /// 0.000585 has 3 zeros between the point and the first significant digit.
    private static func leadingZerosAfterPoint(_ d: Decimal) -> Int {
        let text = string(d)
        guard let dot = text.firstIndex(of: ".") else { return 0 }
        return text[text.index(after: dot)...].prefix { $0 == "0" }.count
    }
}
