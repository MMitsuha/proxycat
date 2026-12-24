import XCTest

@MainActor
final class NetworkDiagnosticsUITests: XCTestCase {
    private func openDiagnostics() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let entry = app.buttons["dashboard.diagnostics"]
        XCTAssertTrue(entry.waitForExistence(timeout: 15))
        entry.tap()
        XCTAssertTrue(app.navigationBars["Network Diagnostics"].waitForExistence(timeout: 5))
        return app
    }

    func testDNSAndTimelineAreAvailableWithoutConnecting() {
        let app = openDiagnostics()
        app.buttons["diagnostics.dns"].tap()
        XCTAssertTrue(app.textFields["dns.name"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["dns.name"].value as? String, "www.apple.com")
        XCTAssertTrue(app.buttons["dns.query"].isEnabled)
        app.navigationBars.buttons.firstMatch.tap()
        let timeline = app.buttons["diagnostics.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        timeline.tap()
        XCTAssertTrue(app.navigationBars["Network Timeline"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["timeline.clear"].exists)
    }

    func testRuleDryRunAndProfileDoctor() {
        let app = openDiagnostics()
        app.buttons["diagnostics.rules"].tap()
        let field = app.textFields["ruleTest.destination"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("example.org")
        app.buttons["ruleTest.run"].tap()
        XCTAssertTrue(app.buttons["ruleTest.save"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        let doctor = app.buttons["diagnostics.doctor"]
        XCTAssertTrue(doctor.waitForExistence(timeout: 5))
        doctor.tap()
        XCTAssertTrue(app.buttons["profileDoctor.refresh"].waitForExistence(timeout: 5))
    }

    func testOfflineWorkbenchRunsBuiltInSample() {
        let app = openDiagnostics()
        let modules = app.buttons["diagnostics.modules"]
        if !modules.isHittable { app.swipeUp() }
        XCTAssertTrue(modules.waitForExistence(timeout: 5))
        modules.tap()
        let workbench = app.buttons["modules.debug"]
        if !workbench.isHittable { app.swipeUp() }
        XCTAssertTrue(workbench.waitForExistence(timeout: 5))
        workbench.tap()
        let run = app.buttons["moduleDebug.run"]
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        run.tap()
        XCTAssertTrue(app.navigationBars["Test Results"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Test completed"].exists)
        XCTAssertTrue(app.staticTexts["moduleDebug.logs"].waitForExistence(timeout: 5))
    }
}
