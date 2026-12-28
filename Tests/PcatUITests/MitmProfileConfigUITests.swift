import XCTest

@MainActor
final class MitmProfileConfigUITests: XCTestCase {
    func testBatchPortsAndRuleOrderSurviveReopening() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        let name = "MITM UI " + UUID().uuidString.prefix(8)
        let row = createProfile(named: name, in: app)

        addTeardownBlock { @MainActor in
            // Relaunching also closes either editor if an assertion failed mid-edit.
            app.terminate()
            app.launch()
            profiles.tap()
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.swipeLeft()
            app.buttons["Delete"].tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        }

        openConfig(for: row, in: app)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "MITM profile settings"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let ports = app.buttons["mitm.ports"]
        let input = app.textViews["mitm.scope.input"]
        let portsBar = app.navigationBars["Ports"]
        let done = portsBar.buttons["Done"]
        ports.tap()
        replaceText(in: input, with: "443, 70000")
        let error = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "70000")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertFalse(done.isEnabled)

        replaceText(in: input, with: "443, 8443\n9443")
        XCTAssertTrue(error.waitForNonExistence(timeout: 5))
        XCTAssertTrue(done.isEnabled)
        done.tap()

        let order = app.buttons["mitm.reorder"]
        let first = app.buttons["mitm.rule.1"]
        let second = app.buttons["mitm.rule.2"]
        scrollTo(second, in: app)
        XCTAssertTrue(first.label.contains("first-path"))
        XCTAssertTrue(second.label.contains("second-path"))
        order.tap()

        let handles = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Reorder"))
        XCTAssertEqual(handles.count, 2)
        // Drag past the first row's midpoint so the drop clearly inserts above it.
        let source = handles.element(boundBy: 1).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let destination = handles.element(boundBy: 0).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        source.press(forDuration: 0.5, thenDragTo: destination)
        order.tap()
        let reordered = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "second-path"), object: first
        )
        wait(for: [reordered], timeout: 5)
        first.tap()
        let enabled = app.switches["mitm.rule.enabled"]
        XCTAssertTrue(enabled.waitForExistence(timeout: 5))
        XCTAssertEqual(enabled.value as? String, "1")
        enabled.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(enabled.value as? String, "0")
        let author = app.textFields["mitm.rule.author"]
        let description = app.descendants(matching: .any)["mitm.rule.description"]
        replaceText(in: author, with: "Example Team")
        replaceText(in: description, with: "Temporarily paused")
        app.navigationBars["Rewrite Rule"].buttons["Save"].tap()
        app.navigationBars.buttons["Save"].tap()

        openConfig(for: row, in: app)
        ports.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        let saved = try XCTUnwrap(input.value as? String)
        XCTAssertEqual(saved.split { $0 == "," || $0.isWhitespace }.map(String.init), ["443", "8443", "9443"])
        portsBar.buttons["Cancel"].tap()
        scrollTo(second, in: app)
        XCTAssertTrue(first.label.contains("second-path"))
        XCTAssertTrue(second.label.contains("first-path"))
        XCTAssertTrue(first.label.contains("Example Team"))
        XCTAssertTrue(first.label.contains("Temporarily paused"))
        XCTAssertTrue(first.label.contains("Disabled"))
        first.tap()
        XCTAssertTrue(enabled.waitForExistence(timeout: 5))
        XCTAssertEqual(enabled.value as? String, "0")
        XCTAssertEqual(author.value as? String, "Example Team")
        XCTAssertEqual(description.value as? String, "Temporarily paused")

        let pattern = app.descendants(matching: .any)["mitm.rule.url"]
        replaceText(in: pattern, with: "[")
        let saveRule = app.navigationBars["Rewrite Rule"].buttons["Save"]
        XCTAssertTrue(saveRule.isEnabled)
        enabled.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["mitm.rule.url.error"].waitForExistence(timeout: 5))
        XCTAssertFalse(saveRule.isEnabled)
    }

    private func createProfile(named name: String, in app: XCUIApplication) -> XCUIElement {
        app.navigationBars.buttons["Add"].tap()
        app.buttons["New / Paste YAML"].tap()
        replaceText(in: app.textFields["profileEditor.name"], with: name)
        let yaml = """
        mode: rule
        mitm:
          enable: false
          ports: [443]
          rules:
            - url: first-path
              action: reject
            - url: second-path
              action: reject
        """
        replaceText(in: app.textViews["profileEditor.yaml"], with: yaml)
        app.navigationBars.buttons["Save"].tap()

        // The unique name selects only this test's profile, even after a relaunch.
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        return row
    }

    private func openConfig(for row: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeRight()
        app.buttons["MITM"].tap()
        XCTAssertTrue(app.buttons["mitm.ports"].waitForExistence(timeout: 10))
    }

    private func replaceText(in field: XCUIElement, with value: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value)
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<5 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(element.isHittable)
    }
}
