import Foundation
import Testing
@testable import Ion

struct HLWireTests {
    private func d(_ s: String) -> Decimal { Decimal(string: s, locale: HLWire.posix)! }

    @Test func wireStringsHaveNoTrailingZerosOrExponent() {
        #expect(HLWire.string(d("1.50")) == "1.5")
        #expect(HLWire.string(d("100")) == "100")
        #expect(HLWire.string(d("0.00000001")) == "0.00000001")
        #expect(HLWire.string(d("0")) == "0")
        #expect(HLWire.string(d("91234.000")) == "91234")
    }

    @Test func pricesKeepFiveSignificantFigures() {
        // BTC (szDecimals 5): one decimal allowed, but 5 figures already used by the integer part.
        #expect(HLWire.validPrice(d("91234.56"), szDecimals: 5, isBuy: true) == d("91234"))
        #expect(HLWire.validPrice(d("91234.56"), szDecimals: 5, isBuy: false) == d("91235"))
        // ETH (szDecimals 4): two decimals allowed, figures bind at one.
        #expect(HLWire.validPrice(d("1670.123"), szDecimals: 4, isBuy: true) == d("1670.1"))
        // Over 5 integer digits: an integer is always valid.
        #expect(HLWire.validPrice(d("123456.7"), szDecimals: 5, isBuy: true) == d("123456"))
        // Under a dollar, szDecimals 0: decimals bind at 6.
        #expect(HLWire.validPrice(d("0.0005851234"), szDecimals: 0, isBuy: true) == d("0.000585"))
        // A price on the grid is untouched in either direction.
        #expect(HLWire.validPrice(d("1.2345"), szDecimals: 1, isBuy: false) == d("1.2345"))
    }

    @Test func marketLimitIsBoundedBySlippage() {
        let mid = d("91234.5")
        let buy = HLWire.marketLimit(mid: mid, isBuy: true, slippage: d("0.01"), szDecimals: 5)
        let sell = HLWire.marketLimit(mid: mid, isBuy: false, slippage: d("0.01"), szDecimals: 5)
        #expect(buy == d("92146")) // 92146.845 rounded down: never pays more than mid + 1%
        #expect(sell == d("90323")) // 90322.155 rounded up: never takes less than mid - 1%
        #expect(HLWire.isValidPrice(buy, szDecimals: 5) && HLWire.isValidPrice(sell, szDecimals: 5))
    }

    @Test func sizesFloorToTheLot() throws {
        #expect(try HLWire.floorSize(d("0.0012345"), szDecimals: 5) == d("0.00123"))
        #expect(try HLWire.floorSize(d("0.29"), szDecimals: 2) == d("0.29"))
        #expect(throws: HLWireError.sizeRoundsToZero(minimum: "0.01")) { try HLWire.floorSize(d("0.009"), szDecimals: 2) }
    }
}
