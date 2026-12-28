import XCTest

@MainActor
extension XCUIApplication {
    func chooseModuleAction(_ title: String) {
        let add = buttons["modules.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        // An empty list already contains these actions. Opening the menu
        // then exposes two buttons with the same label to XCUITest.
        let action = buttons[title]
        if !action.exists { add.tap() }
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
    }

    func deleteTestModule(_ row: XCUIElement, named name: String) {
        let alert = alerts["Delete Module?"]
        let delete = buttons["Delete"]
        row.swipeLeft()
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        // A tap during the swipe animation can close the row without opening the alert.
        if !alert.waitForExistence(timeout: 3), !alerts.firstMatch.exists, !delete.exists {
            row.swipeLeft()
            XCTAssertTrue(delete.waitForExistence(timeout: 5))
            delete.tap()
        }
        guard alert.staticTexts[name].waitForExistence(timeout: 5) else {
            return XCTFail("Could not confirm deletion of the test module \(name)")
        }
        alert.dismissUsingButton("Delete")
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }
}

@MainActor
extension XCUIElement {
    func dismissUsingButton(_ title: String) {
        // The underlying list can already be in the accessibility tree
        // while the alert or editor is still intercepting taps.
        let button = buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        if waitForNonExistence(timeout: 3) { return }
        if button.isHittable { button.tap() }
        XCTAssertTrue(waitForNonExistence(timeout: 5))
    }
}

@MainActor
final class ModulesUITests: XCTestCase {
    private func launchModules() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        openModules(in: app)
        return app
    }

    func testLocalResponseParametersSurviveReopening() {
        let app = launchModules()
        app.chooseModuleAction("Local Response")

        let name = "Module UI " + UUID().uuidString.prefix(8)
        app.textFields["module.name"].enterFixtureText(name)
        let parameters = app.buttons["module.parameters"]
        parameters.tap()
        let message = app.textFields["module.parameter.message"]
        message.enterFixtureText("Test response")
        let fallback = app.switches["module.autoQUIC"]
        XCTAssertEqual(fallback.value as? String, "1")
        fallback.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let policy = app.switches["module.policy"]
        let control = app.switches["module.control"]
        XCTAssertFalse(control.exists)
        policy.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(control.waitForExistence(timeout: 3))
        XCTAssertEqual(control.value as? String, "0")
        control.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(control.value as? String, "1")
        policy.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(control.waitForNonExistence(timeout: 3))
        policy.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(control.waitForExistence(timeout: 3))
        XCTAssertEqual(control.value as? String, "0")
        app.navigationBars["Module Parameters"].buttons.firstMatch.tap()
        app.navigationBars["Module"].buttons["Save"].tap()

        let row = savedModule(named: name, in: app)
        let toggle = app.switches[row.identifier.replacingOccurrences(of: "modules.row.", with: "modules.enabled.")]
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
        row.tap()
        XCTAssertTrue(parameters.waitForExistence(timeout: 5))
        parameters.tap()
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(message.value as? String, "Test response")
        XCTAssertEqual(fallback.value as? String, "0")
        XCTAssertEqual(policy.value as? String, "1")
        XCTAssertEqual(control.value as? String, "0")
    }

    func testSurgePanelFollowsModuleSwitch() {
        let app = launchModules()
        let name = "Panel UI " + UUID().uuidString.prefix(8)
        pasteModule(named: name, source: "[Panel]\nDemo = title=Panel demo, content=Sample contents", in: app)
        app.navigationBars["Module"].buttons["Save"].tap()
        let row = savedModule(named: name, in: app)
        let toggle = app.switches[row.identifier.replacingOccurrences(of: "modules.row.", with: "modules.enabled.")]
        let panel = app.staticTexts.matching(NSPredicate(format: "label == %@", "Sample contents")).firstMatch
        XCTAssertFalse(panel.exists)
        toggle.tap()
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    }

    func testStashTilesUseSavedParametersAfterRelaunchE2E() {
        let app = launchModules()
        let suffix = String(UUID().uuidString.prefix(8))
        let name = "Stash Library " + suffix
        pasteModule(named: name, source: """
        arguments:
          shelf: default
        tiles:
          - name: reading
            title: Reading
            content: Shelf ${args.shelf}
          - name: downloads
            title: Downloads
            content: Offline \(suffix)
        """, in: app)
        app.buttons["module.parameters"].tap()
        replace(app.textFields["module.parameter.shelf"], with: suffix)
        app.navigationBars["Module Parameters"].buttons.firstMatch.tap()
        app.navigationBars["Module"].buttons["Save"].tap()
        let row = savedModule(named: name, in: app)
        XCTAssertTrue(row.label.contains("Stash"))
        let toggle = app.switches[row.identifier.replacingOccurrences(of: "modules.row.", with: "modules.enabled.")]
        let tiles = [app.staticTexts["Shelf \(suffix)"], app.staticTexts["Offline \(suffix)"]]
        for tile in tiles { XCTAssertFalse(tile.exists) }
        toggle.tap()
        for tile in tiles { XCTAssertTrue(tile.waitForExistence(timeout: 5)) }

        app.terminate()
        app.launch()
        openModules(in: app)
        for tile in tiles { XCTAssertTrue(tile.waitForExistence(timeout: 5)) }
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.tap()
        for tile in tiles { XCTAssertTrue(tile.waitForNonExistence(timeout: 5)) }
    }

    func testQuantumultXRedirectAfterRelaunchE2E() {
        let app = launchModules()
        let name = "QX Reader " + UUID().uuidString.prefix(8)
        pasteModule(named: name, source: """
        hostname = reader.test
        (?<=view=)small(?=&) url 307 large
        """, in: app)
        app.navigationBars["Module"].buttons["Save"].tap()
        let row = savedModule(named: name, in: app)
        let id = row.identifier.replacingOccurrences(of: "modules.row.", with: "")

        // Reopen the saved module by name. The workbench starts with its
        // built-in example, which must not supply the result for this test.
        app.terminate()
        app.launch()
        openModules(in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.label.contains("Quantumult X"))
        let enabled = app.switches["modules.enabled.\(id)"]
        XCTAssertEqual(enabled.value as? String, "0")
        app.buttons["modules.debug"].tap()
        let picker = app.buttons["moduleDebug.module"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        app.buttons[name].tap()

        let url = app.textFields["moduleDebug.url"]
        let run = app.buttons["moduleDebug.run"]
        replace(url, with: "https://other.test/books?view=small&page=2")
        run.tap()
        XCTAssertTrue(app.staticTexts["Host or port outside module scope"].waitForExistence(timeout: 5))
        app.navigationBars["Test Results"].buttons.firstMatch.tap()

        replace(url, with: "https://reader.test/books?view=small&page=2")
        run.tap()
        XCTAssertTrue(app.staticTexts["Local Response"].waitForExistence(timeout: 5))
        let response = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@",
            "HTTP 307", "Location: https://reader.test/books?view=large&page=2"
        )).firstMatch
        for _ in 0..<4 {
            if response.exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(response.waitForExistence(timeout: 5))
        app.navigationBars["Test Results"].buttons.firstMatch.tap()
        app.navigationBars["Module Debug Workbench"].buttons["Close"].tap()
        XCTAssertTrue(enabled.waitForExistence(timeout: 5))
        XCTAssertEqual(enabled.value as? String, "0", "Offline replay must not enable the module")
    }

    private func pasteModule(named name: String, source: String, in app: XCUIApplication) {
        app.chooseModuleAction("New / Paste Module")
        app.textFields["module.name"].enterFixtureText(name)
        replace(app.textViews["module.source"], with: source)
    }

    private func savedModule(named name: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            self.openModules(in: app)
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            app.deleteTestModule(row, named: name)
        }
        return row
    }

    private func openModules(in app: XCUIApplication) {
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        let modules = app.buttons["profiles.modules"]
        XCTAssertTrue(modules.waitForExistence(timeout: 5))
        modules.tap()
        XCTAssertTrue(app.buttons["modules.add"].waitForExistence(timeout: 5))
    }

    private func replace(_ input: XCUIElement, with text: String) {
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeKey("a", modifierFlags: .command)
        input.typeText(text)
    }
}
