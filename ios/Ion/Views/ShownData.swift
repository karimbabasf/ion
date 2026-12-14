import Foundation

/// What the screens list. The live feed, except in a DEBUG build launched with `-ionFixtures`:
/// the testnet vault is unfunded, so screenshots of a funded account use sample rows instead.
extension AppModel {
    var shownPositions: [Position] {
        #if DEBUG
        if ScreenshotFixtures.isOn { return ScreenshotFixtures.positions(mids: mids) }
        #endif
        return positions
    }

    var shownOrders: [OpenOrder] {
        #if DEBUG
        if ScreenshotFixtures.isOn { return ScreenshotFixtures.orders(mids: mids) }
        #endif
        return openOrders
    }

    var shownAccount: AccountSummary? {
        #if DEBUG
        if ScreenshotFixtures.isOn { return ScreenshotFixtures.account }
        #endif
        return account
    }

    func shownPosition(_ coin: String) -> Position? { shownPositions.first { $0.coin == coin } }
}

extension StopsModel {
    /// `mids` prices the screenshot sample; the live list ignores it.
    func shownStops(for account: TradingAccount, coin: String, mids: [String: Decimal]) -> [HiddenStop] {
        #if DEBUG
        if ScreenshotFixtures.isOn {
            return ScreenshotFixtures.stops(mids: mids).filter { $0.account == account.tag && $0.coin == coin }
        }
        #endif
        return stops(for: account, coin: coin)
    }

    /// Every stop, for the Mac's hidden stops table.
    func shownAll(mids: [String: Decimal]) -> [HiddenStop] {
        #if DEBUG
        if ScreenshotFixtures.isOn { return ScreenshotFixtures.stops(mids: mids) }
        #endif
        return stops
    }
}
