import XCTest

/// Drives the real app on Hyperliquid testnet: creates a wallet, taps Long and Short 20 times
/// through the UI, and walks every screen for screenshots. Timing is measured inside the app, from
/// the button action to the venue's answer, and written to Documents/latency.csv; this test only
/// presses buttons and waits.
///
/// Run with a reset simulator keychain (ios/scripts/bench.sh does both). Screenshots go to
/// SHOTS_DIR when set (pass TEST_RUNNER_SHOTS_DIR to xcodebuild).
@MainActor
final class TapToFillBench: XCTestCase {
    private let app = XCUIApplication()
    private var shotsDir: String? { ProcessInfo.processInfo.environment["SHOTS_DIR"] }

    func testTwentyOrdersAndEveryScreen() throws {
        continueAfterFailure = false
        app.launchArguments = ["-ionNetwork", "testnet"]
        app.launch()

        let create = app.buttons["createWallet"]
        XCTAssertTrue(create.waitForExistence(timeout: 10), "expected a fresh install with no wallet")
        shot("01-onboarding")
        create.tap()

        let long = app.buttons["long"]
        let short = app.buttons["short"]
        XCTAssertTrue(long.waitForExistence(timeout: 10))

        // Wait for a live price before the first tap.
        let price = app.staticTexts["price"]
        XCTAssertTrue(price.waitForExistence(timeout: 10))
        let priced = NSPredicate(format: "label != '...'")
        expectation(for: priced, evaluatedWith: price)
        waitForExpectations(timeout: 15)

        // The order ticket opens at $100.
        XCTAssertEqual(app.textFields["notional"].value as? String, "100")
        shot("02-trade")

        var receipts: [String] = []
        for i in 0..<20 {
            let button = i.isMultiple(of: 2) ? long : short
            button.tap()
            // The button's accessibility value reads "In progress" until the venue answers.
            let done = NSPredicate(format: "NOT (value CONTAINS 'In progress')")
            expectation(for: done, evaluatedWith: button)
            waitForExpectations(timeout: 8)
            let receipt = app.descendants(matching: .any)["receipt"]
            receipts.append(receipt.exists ? receipt.label : "no receipt")
            if i == 0 { shot("03-trade-receipt") }
            Thread.sleep(forTimeInterval: 0.3)
        }
        print("BENCH receipts:\n" + receipts.joined(separator: "\n"))

        // Limit mode.
        app.buttons["Limit"].tap()
        Thread.sleep(forTimeInterval: 0.8)
        shot("04-trade-limit")
        app.buttons["Market"].tap()

        // Market picker.
        app.buttons["Market BTC. Change market"].tap()
        XCTAssertTrue(app.navigationBars["Markets"].waitForExistence(timeout: 5))
        shot("05-market-picker")
        app.buttons["Done"].tap()

        // Approve: a real vault-signed approveAgent; an unfunded account gets "must deposit".
        let approve = app.buttons["approve"]
        if approve.exists {
            approve.tap()
            Thread.sleep(forTimeInterval: 3)
            shot("06-trade-approve-result")
        }

        app.tabBars.buttons["Positions"].tap()
        Thread.sleep(forTimeInterval: 1)
        shot("07-positions")

        app.tabBars.buttons["Wallet"].tap()
        Thread.sleep(forTimeInterval: 1)
        shot("08-wallet")
        app.swipeUp()
        shot("09-wallet-lower")

        app.buttons["Leverage per coin, Set ahead of trades"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        shot("10-leverage-list")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'BTC'")).firstMatch.tap()
        Thread.sleep(forTimeInterval: 1.5)
        shot("11-leverage-editor")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Save'")).firstMatch.tap()
        Thread.sleep(forTimeInterval: 2)
        shot("12-leverage-save-result")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.buttons["Backup, Not set up"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        shot("13-backup")
    }

    private func shot(_ name: String) {
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = shotsDir {
            try? png.write(to: URL(fileURLWithPath: dir).appending(path: "\(name).png"))
        }
    }
}
