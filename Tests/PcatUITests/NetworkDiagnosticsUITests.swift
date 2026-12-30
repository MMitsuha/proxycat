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
        field.typeText("example.org\n")
        XCTAssertTrue(app.buttons["ruleTest.save"].waitForExistence(timeout: 10))
        let trace = app.buttons["ruleTest.trace"]
        XCTAssertTrue(trace.waitForExistence(timeout: 5))
        trace.tap()
        XCTAssertTrue(app.navigationBars["Rule Trace"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Rule Test"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        let doctor = app.buttons["diagnostics.doctor"]
        XCTAssertTrue(doctor.waitForExistence(timeout: 5))
        doctor.tap()
        XCTAssertTrue(app.buttons["profileDoctor.refresh"].waitForExistence(timeout: 5))
    }

    func testRuleSimulationFieldsAndComparisonNavigation() {
        let app = openDiagnostics()
        app.buttons["diagnostics.rules"].tap()
        let details = app.buttons["ruleTest.metadata"]
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        let source = app.textFields["ruleTest.sourceIP"]
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()
        source.typeText("192.0.2.10")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(details.waitForExistence(timeout: 5))
        details.tap()
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertEqual(source.value as? String, "192.0.2.10")
        app.navigationBars.buttons.firstMatch.tap()
        let comparisons = app.buttons["ruleTest.comparisons"]
        XCTAssertTrue(comparisons.waitForExistence(timeout: 5))
        comparisons.tap()
        XCTAssertTrue(app.navigationBars["Rule Comparisons"].waitForExistence(timeout: 5))
    }

    func testDiagnosticsShowsSurgePreviewWithoutTrustOrVPN() {
        let app = openDiagnostics()
        let modules = app.buttons["diagnostics.modules"]
        if !modules.isHittable { app.swipeUp() }
        XCTAssertTrue(modules.waitForExistence(timeout: 5))
        modules.tap()
        app.chooseModuleAction("Surge Example")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        let enabled = app.switches["module.enabled"]
        XCTAssertTrue(enabled.waitForExistence(timeout: 5))
        XCTAssertEqual(enabled.value as? String, "0")
        app.swipeUp()
        let permission = app.switches["module.allowHTTPS"]
        XCTAssertTrue(permission.waitForExistence(timeout: 5))
        XCTAssertEqual(permission.value as? String, "0")
        XCTAssertTrue(app.staticTexts["api.example.test"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Surge Modules"].waitForExistence(timeout: 5))
    }
}
