import XCTest

@MainActor
final class ModulesUITests: XCTestCase {
    func testLocalResponseParametersSurviveReopening() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        openModules(in: app)
        app.buttons["modules.add"].tap()
        app.buttons["Local Response"].firstMatch.tap()

        let name = "Module UI " + UUID().uuidString.prefix(8)
        replace(app.textFields["module.name"], with: name)
        let parameters = app.buttons["module.parameters"]
        parameters.tap()
        let message = app.textFields["module.parameter.message"]
        replace(message, with: "Test response")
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
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        openModules(in: app)
        app.buttons["modules.add"].tap()
        app.buttons["New / Paste Module"].firstMatch.tap()
        let name = "Panel UI " + UUID().uuidString.prefix(8)
        replace(app.textFields["module.name"], with: name)
        replace(app.textViews["module.source"], with: "[Panel]\nDemo = title=Panel demo, content=Sample contents")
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
            row.swipeLeft()
            app.buttons["Delete"].tap()
            app.alerts.buttons["Delete"].tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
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
