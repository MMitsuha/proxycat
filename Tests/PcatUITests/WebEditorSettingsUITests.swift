import XCTest

final class WebEditorSettingsUITests: XCTestCase {
    @MainActor
    func testTokenIsHiddenAndPortAutoSaves() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["PROXYCAT_WEB_TOKEN"] = "ui-test-token"
        Self.openEditor(in: app)

        let toggle = app.switches["webEditor.enable"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Web editor toggle did not appear")
        let originalToggle = try XCTUnwrap(toggle.value as? String)
        XCTAssertTrue(originalToggle == "0" || originalToggle == "1")
        let portField = app.textFields["webEditor.port"]
        Self.scrollTo(portField, in: app)
        let originalPort = try XCTUnwrap(portField.value as? String)

        addTeardownBlock { @MainActor in
            // Relaunch to clear the keyboard and recover from failed assertions mid-edit.
            Self.openEditor(in: app)
            defer { app.terminate() }
            Self.setToggle(toggle, to: originalToggle)
            Self.scrollTo(portField, in: app)
            try Self.setPort(portField, to: originalPort)
            // The settings screen commits any pending valid edit when it disappears.
            app.navigationBars.buttons.firstMatch.tap()
            Self.openEditor(in: app)
            XCTAssertTrue(toggle.waitForExistence(timeout: 10))
            XCTAssertEqual(toggle.value as? String, originalToggle)
            Self.scrollTo(portField, in: app)
            XCTAssertEqual(portField.value as? String, originalPort)
        }

        Self.scrollTo(toggle, in: app, towardTop: true)
        Self.setToggle(toggle, to: "1")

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
        Self.scrollTo(portField, in: app)
        let replacementPort = originalPort == "47899" ? "47900" : "47899"
        try Self.setPort(portField, to: replacementPort)

        let updatedURL = expectation(
            for: NSPredicate(format: "label CONTAINS %@", ":\(replacementPort)/"),
            evaluatedWith: accessURL
        )
        wait(for: [updatedURL], timeout: 10)
        XCTAssertFalse(app.buttons["保存"].exists)
    }

    @MainActor
    private static func openEditor(in app: XCUIApplication) {
        if app.state != .notRunning { app.terminate() }
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        let settingsTab = app.tabBars.buttons.element(boundBy: 3)
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 20))
        settingsTab.tap()
        let webEditorRow = app.buttons["settings.webEditor"]
        scrollTo(webEditorRow, in: app)
        webEditorRow.tap()
    }

    @MainActor
    private static func setToggle(_ toggle: XCUIElement, to value: String) {
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        guard toggle.value as? String != value else { return }
        // Tap the switch itself inside the Form row's accessibility wrapper.
        let control = toggle.switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 10), .completed)
    }

    @MainActor
    private static func setPort(_ field: XCUIElement, to port: String) throws {
        let currentPort = try XCTUnwrap(field.value as? String)
        guard currentPort != port else { return }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.5)).tap()
        let backspaces = String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentPort.count)
        field.typeText(backspaces + port)
        XCTAssertEqual(field.value as? String, port)
    }

    /// Form rows may not materialize until scrolled into view, so gesture on the window.
    @MainActor
    private static func scrollTo(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        let window = app.windows.firstMatch
        for _ in 0..<12 {
            if element.waitForExistence(timeout: 1), element.isHittable { return }
            guard window.exists else { break }
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.28 : 0.72))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.72 : 0.28))
            from.press(forDuration: 0.15, thenDragTo: to)
        }
        XCTAssertTrue(element.isHittable, "Could not reach \(element.identifier)")
    }
}
