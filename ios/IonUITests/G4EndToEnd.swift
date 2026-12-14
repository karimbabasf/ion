import XCTest

/// G4 end to end on Solana devnet and Hyperliquid testnet, through the real screens: a private
/// balance (set up, test USDC, deposit), a private BTC position funded by the pool, a hidden
/// stop-loss sealed to the enclave and cancelled, a second one 4 bps from the mark left to fire,
/// the close that returns the funds, and a withdrawal.
///
/// Needs the relayer tunnel on 127.0.0.1:8787 and the Shield bridge on 127.0.0.1:8788. Run with a
/// reset simulator keychain (ios/scripts/e2e.sh does both). Screenshots go to SHOTS_DIR when set
/// (pass TEST_RUNNER_SHOTS_DIR to xcodebuild), named g4-NN-<what>.png.
@MainActor
final class G4EndToEnd: XCTestCase {
    private let app = XCUIApplication()
    private var shotsDir: String? { ProcessInfo.processInfo.environment["SHOTS_DIR"] }
    private var shotIndex = 0
    private let started = Date()

    func testPrivateBalanceHiddenStopsAndPrivatePosition() throws {
        continueAfterFailure = false
        app.launchArguments = ["-ionNetwork", "testnet", "-ionRelayer", "http://127.0.0.1:8787", "-ionShieldBridge", "http://127.0.0.1:8788"]
        app.launch()

        let create = app.buttons["createWallet"]
        XCTAssertTrue(create.waitForExistence(timeout: 15), "expected a fresh install with no wallet")
        create.tap()
        XCTAssertTrue(app.buttons["long"].waitForExistence(timeout: 15))
        let price = app.staticTexts["price"]
        wait("a live price", timeout: 30) { price.exists && (price.value as? String).map { $0 != "\u{2026}" } == true }

        // 1. Private balance: set up, test USDC, deposit 100.
        tab("Wallet")
        let setUp = app.buttons["setUpPrivate"]
        XCTAssertTrue(setUp.waitForExistence(timeout: 10))
        shot("wallet-private-not-set-up")
        setUp.tap()
        shot("wallet-private-setting-up", after: 1)
        let balance = app.staticTexts["privateBalance"]
        waitShield("the private balance to be set up", timeout: 240) { balance.exists && !self.shieldBusy }
        log("set up, balance \(balance.label)")
        shot("wallet-private-empty")

        app.buttons["deposit"].tap()
        let getUSDC = app.buttons["getTestUSDC"]
        XCTAssertTrue(getUSDC.waitForExistence(timeout: 10))
        shot("deposit-sheet")
        getUSDC.tap()
        let walletUSDC = app.staticTexts["walletUSDC"]
        waitShield("test USDC in the devnet wallet", timeout: 120) { (self.money(walletUSDC) ?? 0) >= 1000 && !self.shieldBusy }
        log("devnet wallet \(walletUSDC.label)")
        replaceText(app.textFields["transferAmount"], with: "100")
        dismissKeyboard()
        shot("deposit-filled")
        app.buttons["confirmTransfer"].tap()
        shot("deposit-in-progress", after: 2)
        waitShield("the deposit sheet to close", timeout: 300) { !getUSDC.exists }
        wait("the private balance to read 100", timeout: 120) { abs((self.money(balance) ?? 0) - 100) < 0.005 }
        log("deposited, balance \(balance.label)")
        shot("wallet-private-100")
        app.swipeUp()
        shot("wallet-safety-stop")

        // 2. Trade: Private on, funding 100, $20, Long BTC.
        tab("Trade")
        XCTAssertTrue(app.buttons["Market BTC. Change market"].exists, "a fresh install trades BTC")
        let privateSwitch = app.switches["privateSwitch"]
        XCTAssertTrue(privateSwitch.waitForExistence(timeout: 10))
        turnOn(privateSwitch)
        app.buttons["funding100"].tap()
        replaceText(app.textFields["notional"], with: "20")
        dismissKeyboard()
        shot("trade-private")
        let opening = Date()
        // From here the pool's testnet USDC sits on a fresh address whose key only this install
        // holds: whatever fails, send it back before the run ends.
        addTeardownBlock { @MainActor in G4Recovery.returnEveryPrivatePosition(self.app) }
        app.buttons["long"].tap()
        shot("trade-private-funding", after: 3)

        // 3. The private BTC position: fund_request, the batch window, the stand-in payment, the order.
        tab("Positions")
        shot("positions-private-funding", after: 1)
        let addStop = app.buttons["addStop"]
        waitShield("the private BTC position to open", timeout: 240) { addStop.exists }
        log("private position open after \(Int(Date().timeIntervalSince(opening))) s")
        XCTAssertTrue(app.descendants(matching: .any)["privateTag"].exists)
        shot("positions-private-open", after: 2)

        // 4. Hidden stop-loss 2% away: sealed, watched by the enclave, then cancelled.
        addStop.tap()
        let seal = app.buttons["sealStop"]
        XCTAssertTrue(seal.waitForExistence(timeout: 10))
        shot("add-stop-sheet")
        app.buttons["kindTakeProfit"].tap()
        shot("add-take-profit-sheet")
        app.buttons["kindStop"].tap()
        log("stop prefill \(app.textFields["stopPrice"].value as? String ?? "?"), \(app.staticTexts["stopMark"].label)")
        let sealing = Date()
        seal.tap()
        waitSheetClosed(seal)
        shot("stop-sealing", after: 1)
        waitStop("Watched by enclave", timeout: 240)
        log("stop watched by the enclave after \(Int(Date().timeIntervalSince(sealing))) s")
        shot("stop-watched")

        app.buttons["cancelStop"].firstMatch.tap()
        wait("the cancelled stop to go", timeout: 180) { !self.app.buttons["cancelStop"].exists }
        log("stop cancelled")
        shot("stop-cancelled")

        // 5. A stop-loss 4 bps under the mark, left up to 6 minutes to fire.
        addStop.tap()
        XCTAssertTrue(seal.waitForExistence(timeout: 10))
        let markLabel = app.staticTexts["stopMark"].label
        guard let mark = Self.number(in: markLabel) else { return XCTFail("no mark in \(markLabel)") }
        let trigger = (mark * (1 - 0.0004)).rounded(.down)
        replaceText(app.textFields["stopPrice"], with: String(Int(trigger)))
        dismissKeyboard()
        log("near stop at \(Int(trigger)), mark \(mark)")
        shot("near-stop-sheet")
        seal.tap()
        waitSheetClosed(seal)
        let armedBy = Date().addingTimeInterval(240)
        var fired = false
        var watchedAt: Date?
        let deadline = Date().addingTimeInterval(6 * 60)
        while Date() < deadline {
            let row = stopRowLabel()
            if row.contains("Fired") { fired = true; break }
            if watchedAt == nil, row.contains("Watched by enclave") { watchedAt = .now; shot("near-stop-watched") }
            if clearShown, !row.contains("Fired") { return XCTFail("near stop failed: \(row)") }
            if watchedAt == nil, Date() > armedBy { return XCTFail("near stop never armed: \(row)") }
            Thread.sleep(forTimeInterval: 2)
        }
        log("near stop fired: \(fired ? "yes" : "no") (\(stopRowLabel()))")
        if fired {
            shot("near-stop-fired", after: 3)
        } else {
            shot("near-stop-not-fired")
            app.buttons["cancelStop"].firstMatch.tap()
            wait("the unfired stop to be cancelled", timeout: 180) { !self.app.buttons["cancelStop"].exists }
        }

        // 6. Close (or, after the stop fired, return the funds) and see the balance come back.
        let close = app.buttons["closePrivate"]
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        close.tap()
        shot("closing-private", after: 2)
        waitShield("the private position to close and return", timeout: 300) { !close.exists && !self.shieldBusy }
        if app.buttons["cancelStop"].exists {
            shot("fired-stop-without-position")
            app.buttons["cancelStop"].firstMatch.tap()
            wait("the fired stop to clear", timeout: 30) { !self.app.buttons["cancelStop"].exists }
        }
        tab("Wallet")
        app.swipeDown()
        wait("the private balance to come back near 100", timeout: 180) {
            guard let value = self.money(balance) else { return false }
            return value > 95 && value < 100
        }
        let afterClose = money(balance) ?? 0
        log("returned, balance \(balance.label) (round trip cost \(String(format: "%.4f", 100 - afterClose)) USDC)")
        shot("wallet-after-close")

        // 7. Withdraw 10 to a fresh address.
        app.buttons["withdraw"].tap()
        let amount = app.textFields["transferAmount"]
        XCTAssertTrue(amount.waitForExistence(timeout: 10))
        replaceText(amount, with: "10")
        dismissKeyboard()
        shot("withdraw-sheet")
        let confirm = app.buttons["confirmTransfer"]
        confirm.tap()
        waitShield("the withdraw sheet to close", timeout: 300) { !confirm.exists }
        wait("the balance to drop by 10", timeout: 60) { abs((self.money(balance) ?? 0) - (afterClose - 10)) < 0.005 }
        log("withdrew 10, balance \(balance.label); \(app.staticTexts["lastWithdrawal"].label)")
        shot("wallet-after-withdraw")
        log("done in \(Int(Date().timeIntervalSince(started))) s, near stop fired: \(fired ? "yes" : "no")")
    }

    // MARK: helpers

    private var shieldBusy: Bool { app.descendants(matching: .any)["shieldProgress"].exists }
    private var clearShown: Bool { app.buttons.matching(NSPredicate(format: "identifier == 'cancelStop' AND label BEGINSWITH 'Clear'")).count > 0 }

    private func stopRowLabel() -> String {
        let row = app.descendants(matching: .any).matching(identifier: "stopRow").firstMatch
        return row.exists ? row.label : "no stop row"
    }

    private func tab(_ name: String) {
        app.tabBars.buttons[name].tap()
        Thread.sleep(forTimeInterval: 0.6)
    }

    private func turnOn(_ toggle: XCUIElement) {
        // A SwiftUI toggle only flips from the switch itself, at the row's trailing edge.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        if toggle.value as? String != "1" { toggle.switches.firstMatch.tap() }
        XCTAssertEqual(toggle.value as? String, "1", "the Private switch did not turn on")
    }

    /// Puts the caret at the end of a short field, deletes what is there and types `text`.
    private func replaceText(_ field: XCUIElement, with text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        let current = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2) + text)
    }

    private func dismissKeyboard() {
        let done = app.buttons["Done"].firstMatch
        if app.keyboards.count > 0, done.exists { done.tap() }
        Thread.sleep(forTimeInterval: 0.4)
    }

    private func waitSheetClosed(_ seal: XCUIElement) {
        wait("the stop sheet to close", timeout: 180) {
            if self.app.descendants(matching: .any)["stopError"].exists { return true }
            return !seal.exists
        }
        let error = app.descendants(matching: .any)["stopError"]
        if error.exists { XCTFail("seal refused: \(error.label)") }
    }

    private func waitStop(_ state: String, timeout: TimeInterval) {
        wait("a stop that reads \(state)", timeout: timeout) {
            if self.clearShown { XCTFail("stop failed: \(self.stopRowLabel())"); return true }
            return self.stopRowLabel().contains(state)
        }
    }

    /// Waits on `done`, failing at once with the model's words when a Shield action ends in an error.
    private func waitShield(_ what: String, timeout: TimeInterval, _ done: @escaping () -> Bool) {
        wait(what, timeout: timeout) {
            if done() { return true }
            let error = self.app.descendants(matching: .any)["shieldError"]
            if error.exists, !self.shieldBusy {
                XCTFail("\(what): \(error.label)")
                return true
            }
            return false
        }
    }

    private func wait(_ what: String, timeout: TimeInterval, _ done: @escaping () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if done() { return }
            Thread.sleep(forTimeInterval: 1)
        }
        let progress = app.descendants(matching: .any)["shieldProgress"]
        XCTFail("timed out after \(Int(timeout)) s waiting for \(what)\(progress.exists ? " (still: \(progress.label))" : "")")
    }

    private func money(_ element: XCUIElement) -> Double? {
        element.exists ? Self.number(in: element.label) : nil
    }

    static func number(in text: String) -> Double? {
        let digits = text.filter { $0.isNumber || $0 == "." || $0 == "-" }
        return Double(digits)
    }

    private func log(_ text: String) {
        print("E2E +\(Int(Date().timeIntervalSince(started)))s \(text)")
    }

    private func shot(_ name: String, after delay: TimeInterval = 0.5) {
        Thread.sleep(forTimeInterval: delay)
        shotIndex += 1
        let file = String(format: "g4-%02d-%@", shotIndex, name)
        let png = XCUIScreen.main.screenshot().pngRepresentation
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = file
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = shotsDir {
            try? png.write(to: URL(fileURLWithPath: dir).appending(path: "\(file).png"))
        }
    }
}

/// Sends every private position's funds back to the pool from the app on screen. Runs after a
/// failed end-to-end run, and on its own (`e2e.sh <udid> <out> recover`) for an install a crashed
/// run left behind: a later run resets the keychain, and with it the only copy of those keys.
@MainActor
enum G4Recovery {
    static func returnEveryPrivatePosition(_ app: XCUIApplication) {
        guard app.state == .runningForeground else { return }
        app.tabBars.buttons["Positions"].tap()
        let close = app.buttons["closePrivate"].firstMatch
        let busy = app.descendants(matching: .any)["shieldProgress"]
        let end = Date().addingTimeInterval(600)
        while Date() < end {
            if !close.exists && !busy.exists { break }
            if close.exists, close.isEnabled, !busy.exists {
                print("E2E recovery: returning \(close.label)")
                close.tap()
            }
            Thread.sleep(forTimeInterval: 3)
        }
        let error = app.descendants(matching: .any)["shieldError"]
        print("E2E recovery: \(close.exists ? "still open" : "nothing left open")\(error.exists ? ", last error: \(error.label)" : "")")
    }
}

@MainActor
final class G4Recover: XCTestCase {
    func testReturnEveryPrivatePosition() {
        let app = XCUIApplication()
        app.launchArguments = ["-ionNetwork", "testnet", "-ionRelayer", "http://127.0.0.1:8787", "-ionShieldBridge", "http://127.0.0.1:8788"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Positions"].waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 5)
        G4Recovery.returnEveryPrivatePosition(app)
        XCTAssertFalse(app.buttons["closePrivate"].exists, "a private position is still open")
    }
}
