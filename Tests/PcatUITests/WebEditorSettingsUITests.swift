import XCTest

final class WebEditorSettingsUITests: XCTestCase {
    func testTokenIsHiddenAndPortAutoSaves() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["PROXYCAT_WEB_TOKEN"] = "ui-test-token"
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let settingsTab = app.tabBars.buttons.element(boundBy: 3)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()

        // The Web UI section sits below the fold, and Form rows only
        // materialize once they are close to the viewport. Later settings
        // additions pushed the row out of the first screen, so scroll
        // until it exists instead of assuming it is on screen.
        let webEditorRow = app.buttons["settings.webEditor"]
        scrollUntilExists(webEditorRow, in: app)
        XCTAssertTrue(webEditorRow.waitForExistence(timeout: 5))
        webEditorRow.tap()

        // Wait for the screen to mount instead of relying on a fixed sleep;
        // querying `exists` too early silently skipped the toggle tap and
        // produced a misleading "no access URL" failure.
        let toggle = app.switches["webEditor.enable"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Web editor toggle did not appear")
        if (toggle.value as? String) == "0" {
            // The identifier lands on the accessibility wrapper for the
            // whole Form row; tapping its center hits the label and, on
            // iOS 26, does not flip the switch. Tap the actual control.
            let control = toggle.switches.firstMatch
            if control.exists {
                control.tap()
            } else {
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            }
        }
        let turnedOn = expectation(
            for: NSPredicate(format: "value == '1'"),
            evaluatedWith: toggle
        )
        wait(for: [turnedOn], timeout: 10)

        let accessURL = app.staticTexts["webEditor.accessURL"]
        XCTAssertTrue(accessURL.waitForExistence(timeout: 10))

        // The full token must not be rendered anywhere on the settings page.
        let tokenText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "ui-test-token")
        )
        XCTAssertEqual(tokenText.count, 0)
        let tokenLike = app.staticTexts.matching(
            NSPredicate(format: "label MATCHES %@", "[0-9a-f]{64}")
        )
        XCTAssertEqual(tokenLike.count, 0)

        // Editing the port applies automatically; there is no Save button.
        let portField = app.textFields["webEditor.port"]
        XCTAssertTrue(portField.waitForExistence(timeout: 5))
        let existingPort = try XCTUnwrap(portField.value as? String)
        let replacementPort = existingPort == "47899" ? "47900" : "47899"
        // The text is right aligned. Tapping the center can put the caret
        // before the digits, where backspace has no effect.
        portField.coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.5)).tap()
        let backspaces = String(repeating: XCUIKeyboardKey.delete.rawValue, count: existingPort.count)
        portField.typeText(backspaces + replacementPort)
        XCTAssertEqual(portField.value as? String, replacementPort)

        let updatedURL = expectation(
            for: NSPredicate(format: "label CONTAINS %@", ":\(replacementPort)/"),
            evaluatedWith: accessURL
        )
        wait(for: [updatedURL], timeout: 10)
        XCTAssertFalse(app.buttons["保存"].exists)
    }

    /// Swipes the settings list upward until `element` materializes. Form
    /// rows below the fold do not exist in the hierarchy until scrolled
    /// into view, and iOS 26 does not expose the settings Form as a
    /// queryable scroll container, so the gesture is driven from window
    /// coordinates instead of a table/scrollview element.
    private func scrollUntilExists(_ element: XCUIElement, in app: XCUIApplication) {
        let window = app.windows.firstMatch
        for _ in 0..<12 {
            if element.waitForExistence(timeout: 1) { return }
            guard window.exists else { return }
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
            from.press(forDuration: 0.15, thenDragTo: to)
        }
    }
}
