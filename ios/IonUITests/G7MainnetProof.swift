import XCTest

/// Hyperliquid MAINNET with zero funds, through the real screens: a fresh install launched with
/// `-ionNetwork mainnet` creates a wallet, approves its trading key and taps Long. The account is
/// empty, so the venue rejects both, and its rejections name the signer it recovered:
///
/// - approveAgent: "Must deposit before performing actions. User: 0x<vault>". The app shows the
///   deposit step only when that address is this vault, so the text on screen proves the vault
///   signed a valid mainnet approveAgent (hyperliquidChain Mainnet, chain id 0xa4b1).
/// - the order: "User or API Wallet 0x<fast key> does not exist." The app shows "approve your
///   trading key" only when that address is this fast key, so it proves a valid mainnet L1
///   signature (source "a").
///
/// The venue's exact words land in Documents/mainnet.latency.csv, which scripts/mainnet-proof.sh
/// pulls. Run on a dedicated simulator with a reset keychain. Screenshots go to SHOTS_DIR.
@MainActor
final class G7MainnetProof: XCTestCase {
    private let app = XCUIApplication()
    private var shotsDir: String? { ProcessInfo.processInfo.environment["SHOTS_DIR"] }
    private var shotIndex = 0

    func testZeroFundsMainnetRejectionsNameOurKeys() throws {
        continueAfterFailure = false
        app.launchArguments = ["-ionNetwork", "mainnet"]
        app.launch()

        let create = app.buttons["createWallet"]
        XCTAssertTrue(create.waitForExistence(timeout: 15), "expected a fresh install with no mainnet wallet")
        XCTAssertEqual(app.staticTexts["networkLabel"].label, "MAINNET, real money")
        shot("onboarding-mainnet")
        create.tap()

        let long = app.buttons["long"]
        XCTAssertTrue(long.waitForExistence(timeout: 15))
        XCTAssertTrue(banner.exists, "Trade shows the mainnet banner")
        let price = app.staticTexts["price"]
        wait("a live mainnet price", timeout: 30) { price.exists && (price.value as? String).map { $0 != "\u{2026}" } == true }
        print("G7 BTC on mainnet: \(price.value as? String ?? "?")")
        shot("trade-mainnet")

        // Approve on the Wallet tab: the vault signs approveAgent for the fresh fast key.
        tab("Wallet")
        XCTAssertTrue(banner.exists, "Wallet shows the mainnet banner")
        XCTAssertEqual(app.staticTexts["networkName"].label, "Mainnet, real money")
        shot("wallet-mainnet")
        let approve = app.buttons["approveTrading"]
        XCTAssertTrue(approve.waitForExistence(timeout: 10))
        approve.tap()
        let answer = app.staticTexts["approveError"]
        wait("the venue's answer to approveAgent", timeout: 20) { answer.exists }
        print("G7 approve on screen: \(answer.label)")
        XCTAssertEqual(answer.label, "Deposit USDC to this wallet first, then approve.",
                       "the deposit step shows only when the venue names this vault")
        shot("wallet-approve-mainnet")
        app.swipeUp()
        shot("wallet-lower-mainnet", after: 1)

        // Long at market: the fast key signs an L1 order the venue cannot place.
        tab("Trade")
        long.tap()
        let receipt = app.descendants(matching: .any)["receipt"]
        wait("the venue's answer to the order", timeout: 20) { receipt.exists }
        print("G7 order on screen: \(receipt.label)")
        XCTAssertTrue(receipt.label.contains("Rejected. Approve your trading key on the Wallet tab first."),
                      "friendly() shows this only when the venue names this fast key: \(receipt.label)")
        shot("trade-long-mainnet")

        tab("Positions")
        XCTAssertTrue(banner.exists, "Positions shows the mainnet banner")
        shot("positions-mainnet")
    }

    private var banner: XCUIElement { app.descendants(matching: .any)["networkBanner"].firstMatch }

    private func tab(_ name: String) {
        app.tabBars.buttons[name].tap()
        Thread.sleep(forTimeInterval: 0.8)
    }

    private func wait(_ what: String, timeout: TimeInterval, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if done() { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTFail("timed out after \(Int(timeout)) s waiting for \(what)")
    }

    private func shot(_ name: String, after delay: TimeInterval = 0.5) {
        Thread.sleep(forTimeInterval: delay)
        shotIndex += 1
        let file = String(format: "g7-%02d-%@", shotIndex, name)
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = file
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = shotsDir { try? png.write(to: URL(fileURLWithPath: dir).appending(path: "\(file).png")) }
    }
}
