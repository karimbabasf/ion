import XCTest

/// Every screen of the 2026-12 redesign, for review (scripts/shots.sh). Testnet, a fresh wallet
/// per test, and no order ever leaves the phone: the one Short tap is stopped by the hidden stop
/// check. The funded screens use `-ionFixtures` (DEBUG sample positions), because the testnet vault
/// is unfunded.
@MainActor
final class RedesignShots: XCTestCase {
    private let app = XCUIApplication()
    private var shotsDir: String? { ProcessInfo.processInfo.environment["SHOTS_DIR"] }

    func testEveryScreen() throws {
        continueAfterFailure = false
        app.launchArguments = ["-ionNetwork", "testnet"]
        app.launch()

        let create = app.buttons["createWallet"]
        XCTAssertTrue(create.waitForExistence(timeout: 15), "expected a fresh install with no wallet")
        shot("01-onboarding")
        create.tap()
        let mid = waitForPrice()
        waitForChart()
        shot("02-trade")

        // The hidden stop on the ticket, 2% under the price: drawn on the chart as you type.
        let stopSwitch = app.switches["hiddenStopSwitch"]
        XCTAssertTrue(stopSwitch.waitForExistence(timeout: 5))
        turnOn(stopSwitch)
        let stopField = app.textFields["orderStopPrice"]
        XCTAssertTrue(stopField.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.6)
        stopField.tap()
        stopField.typeText(String(Int((mid * 0.98).rounded())))
        dismissKeyboard()
        shot("03-trade-hidden-stop")

        // Short with a stop under the price: refused before anything is sent.
        app.buttons["short"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["formError"].waitForExistence(timeout: 3))
        shot("04-trade-stop-check")

        app.buttons["leverageChip"].tap()
        XCTAssertTrue(app.navigationBars["Leverage"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1.5)
        shot("05-leverage-sheet")
        app.buttons["Close"].tap()
        Thread.sleep(forTimeInterval: 0.8)

        app.buttons["Limit"].tap()
        Thread.sleep(forTimeInterval: 0.6)
        app.swipeUp()
        shot("06-trade-limit-scrolled")
        app.swipeDown()
        app.buttons["Market"].tap()

        app.buttons["marketPicker"].tap()
        XCTAssertTrue(app.navigationBars["Markets"].waitForExistence(timeout: 5))
        shot("07-market-picker")
        app.buttons["Done"].tap()

        tab("Positions")
        shot("08-positions-empty")
        tab("Wallet")
        shot("09-wallet")
        app.swipeUp()
        shot("10-wallet-lower")

    }

    /// Sample positions (DEBUG fixtures) for the funded screens. Its own fresh install: a relaunch
    /// would stop at the trading key's passcode sheet.
    func testFundedScreens() throws {
        continueAfterFailure = false
        app.launchArguments = ["-ionNetwork", "testnet", "-ionFixtures"]
        app.launch()
        let create = app.buttons["createWallet"]
        XCTAssertTrue(create.waitForExistence(timeout: 15), "expected a fresh install with no wallet")
        create.tap()
        _ = waitForPrice()
        waitForChart()
        shot("11-trade-with-position")
        tab("Positions")
        Thread.sleep(forTimeInterval: 1)
        shot("12-positions")
        app.swipeUp()
        shot("13-positions-lower")
        app.swipeDown()
        app.buttons["addStop"].firstMatch.tap()
        XCTAssertTrue(app.buttons["sealStop"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        shot("14-add-hidden-stop")
        app.buttons["Close"].tap()
        tab("Wallet")
        shot("15-wallet-funded")
    }

    /// The funded screens at an accessibility text size: fact rows stack instead of cutting off.
    func testLargeText() throws {
        continueAfterFailure = false
        app.launchArguments = ["-ionNetwork", "testnet", "-ionFixtures",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        let create = app.buttons["createWallet"]
        XCTAssertTrue(create.waitForExistence(timeout: 15), "expected a fresh install with no wallet")
        create.tap()
        _ = waitForPrice()
        waitForChart()
        shot("16-large-text-trade")
        app.swipeUp()
        shot("17-large-text-trade-ticket")
        tab("Positions")
        shot("18-large-text-positions")
        tab("Wallet")
        shot("19-large-text-wallet")
    }

    /// Waits for a live BTC price and returns it.
    private func waitForPrice() -> Double {
        let price = app.staticTexts["price"]
        XCTAssertTrue(price.waitForExistence(timeout: 15))
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let text = price.value as? String, let value = Double(text.replacingOccurrences(of: ",", with: "")) { return value }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTFail("no live price")
        return 0
    }

    private func waitForChart() {
        XCTAssertTrue(app.descendants(matching: .any)["priceChart"].waitForExistence(timeout: 20), "the chart did not load")
        Thread.sleep(forTimeInterval: 1)
    }

    private func tab(_ name: String) {
        app.tabBars.buttons[name].tap()
        Thread.sleep(forTimeInterval: 1)
    }

    private func turnOn(_ toggle: XCUIElement) {
        // A SwiftUI toggle only flips from the switch itself, at the row's trailing edge.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        if toggle.value as? String != "1" { toggle.switches.firstMatch.tap() }
        XCTAssertEqual(toggle.value as? String, "1", "the hidden stop switch did not turn on")
    }

    private func dismissKeyboard() {
        let done = app.buttons["Done"].firstMatch
        if app.keyboards.count > 0, done.exists { done.tap() }
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shotsDir {
            try? png.write(to: URL(fileURLWithPath: shotsDir).appending(path: "\(name).png"))
        }
    }
}
