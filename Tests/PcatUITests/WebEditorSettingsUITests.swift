import XCTest

@MainActor
final class WebEditorSettingsUITests: XCTestCase {
    func testTokenIsHiddenAndPortAutoSaves() throws {
        let app = launchSimplifiedChinese(environment: ["PROXYCAT_WEB_TOKEN": "ui-test-token"])
        Self.navigateToEditor(in: app)

        let toggle = app.switches["webEditor.enable"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Web editor toggle did not appear")
        let originalToggle = try XCTUnwrap(toggle.value as? String)
        XCTAssertTrue(originalToggle == "0" || originalToggle == "1")
        let portField = app.textFields["webEditor.port"]
        app.scrollTo(portField, maxAttempts: 12, requireHittable: true)
        let originalPort = try XCTUnwrap(portField.value as? String)

        addTeardownBlock { @MainActor in
            // Relaunch to clear the keyboard and recover from failed assertions mid-edit.
            Self.reopenEditor(in: app)
            defer { app.terminate() }
            app.setSwitch(toggle, to: originalToggle, scroll: false, timeout: 10)
            app.scrollTo(portField, maxAttempts: 12, requireHittable: true)
            try Self.setPort(portField, to: originalPort)
            // The settings screen commits any pending valid edit when it disappears.
            app.navigationBars.buttons.firstMatch.tap()
            Self.reopenEditor(in: app)
            XCTAssertTrue(toggle.waitForExistence(timeout: 10))
            XCTAssertEqual(toggle.value as? String, originalToggle)
            app.scrollTo(portField, maxAttempts: 12, requireHittable: true)
            XCTAssertEqual(portField.value as? String, originalPort)
        }

        app.scrollTo(toggle, towardTop: true, maxAttempts: 12, requireHittable: true)
        app.setSwitch(toggle, to: "1", scroll: false, timeout: 10)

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
        app.scrollTo(portField, maxAttempts: 12, requireHittable: true)
        let replacementPort = originalPort == "47899" ? "47900" : "47899"
        try Self.setPort(portField, to: replacementPort)

        let updatedURL = expectation(
            for: NSPredicate(format: "label CONTAINS %@", ":\(replacementPort)/"),
            evaluatedWith: accessURL
        )
        wait(for: [updatedURL], timeout: 10)
        XCTAssertFalse(app.buttons["保存"].exists)
    }

    private static func reopenEditor(in app: XCUIApplication) {
        if app.state != .notRunning { app.terminate() }
        app.launch()
        navigateToEditor(in: app)
    }

    private static func navigateToEditor(in app: XCUIApplication) {
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let settingsTab = app.tabBars.buttons.element(boundBy: 3)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()
        let webEditorRow = app.buttons["settings.webEditor"]
        app.scrollTo(webEditorRow, maxAttempts: 12, requireHittable: true)
        webEditorRow.tap()
    }

    private static func setPort(_ field: XCUIElement, to port: String) throws {
        let currentPort = try XCTUnwrap(field.value as? String)
        guard currentPort != port else { return }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.5)).tap()
        let backspaces = String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentPort.count)
        field.typeText(backspaces + port)
        XCTAssertEqual(field.value as? String, port)
    }
}
