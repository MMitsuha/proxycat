import XCTest

@MainActor
final class ScriptJobDeviceUITests: XCTestCase {
    func testManualInputAndSystemNotification() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("This test uses the signed packet tunnel on a physical device.")
        #else
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PROXYCAT_DEVICE_UI_TEST"] == "1",
                          "Set PROXYCAT_DEVICE_UI_TEST=1 to run the signed tunnel and notification UI test.")
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let dashboard = app.tabBars.buttons["Dashboard"]
        XCTAssertTrue(dashboard.waitForExistence(timeout: 15))
        dashboard.tap()
        // SwiftUI may propagate a container identifier to this button.
        // Resolve it by the action it presents to VoiceOver.
        let toggle = app.buttons.matching(NSPredicate(format: "label IN %@", ["Connect", "Disconnect"])).firstMatch
        let wasConnected = try settled(toggle)

        let profiles = app.tabBars.buttons["Profiles"]
        profiles.tap()
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'profile.row.'"))
        let selected = rows.matching(NSPredicate(format: "selected == YES")).firstMatch
        let original = selected.exists ? selected.identifier : nil
        guard original != nil || !rows.firstMatch.exists else {
            throw XCTSkip("Could not identify the active profile to restore.")
        }
        let token = String(UUID().uuidString.prefix(8))
        let name = "ProxyCat test " + token
        let row = rows.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        let note = "ProxyCat notice " + token
        let yaml = """
        mode: direct
        mitm:
          enable: true
          domain: [job-test.invalid]
          jobs:
            - name: echo-notice
              script: |
                function run(event, done) {
                  const submitted = notify('\(note)', event.input)
                  done(event.trigger + ' ' + event.input + ' ' + submitted)
                }
        """

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard dashboard.waitForExistence(timeout: 12) else { XCTFail("Could not restore profile"); return }
            dashboard.tap()
            let connected = try self.settled(toggle)
            if !wasConnected && connected {
                toggle.tap()
                try self.waitForToggle(toggle, connected: false)
            }
            profiles.tap()
            if let original {
                let previous = app.descendants(matching: .any).matching(identifier: original).firstMatch
                try self.reveal(previous, in: app)
                previous.tap()
                XCTAssertTrue(previous.isSelected)
            }
            if row.exists {
                try self.reveal(row, in: app)
                row.swipeLeft()
                app.buttons["Delete"].tap()
                XCTAssertTrue(row.waitForNonExistence(timeout: 5))
            }
            if wasConnected {
                dashboard.tap()
                if try !self.settled(toggle) { toggle.tap() }
                try self.waitForToggle(toggle, connected: true)
            }
        }

        app.navigationBars.buttons["Add"].tap()
        app.buttons["New / Paste YAML"].tap()
        replace(app.textFields["profileEditor.name"], with: name)
        replace(app.textViews["profileEditor.yaml"], with: yaml)
        app.navigationBars.buttons["Save"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        try reveal(row, in: app)
        row.tap()
        XCTAssertTrue(row.isSelected)
        dashboard.tap()
        if !wasConnected {
            toggle.tap()
            // An unconfigured device can show the OS VPN installation prompt.
            // Any passcode confirmation stays with the device owner.
        }
        try waitForToggle(toggle, connected: true)
        app.tabBars.buttons["Settings"].tap()
        let jobs = app.buttons["settings.scriptJobs"]
        try reveal(jobs, in: app)
        jobs.tap()
        let notifications = app.buttons["Allow Script Notifications"]
        if notifications.waitForExistence(timeout: 2) {
            notifications.tap()
            // The OS presents this in the device language.
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let allow = springboard.alerts.buttons.matching(
                NSPredicate(format: "label IN %@", ["Allow", "允许", "允許", "許可", "Разрешить"])
            ).firstMatch
            if allow.waitForExistence(timeout: 3) { allow.tap() }
        }
        let authorized = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Script notifications are allowed.")
        ).firstMatch
        let permissionGranted = authorized.waitForExistence(timeout: 3)
        let job = app.buttons["echo-notice"]
        XCTAssertTrue(job.waitForExistence(timeout: 15))
        job.tap()
        let field = app.descendants(matching: .any).matching(identifier: "scriptJob.input").firstMatch
        field.tap()
        field.typeText(token)
        app.buttons["scriptJob.run"].tap()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let banner = springboard.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", note)
        ).firstMatch
        let displayed = banner.waitForExistence(timeout: 8)
        let output = app.staticTexts["manual " + token + " true"]
        XCTAssertTrue(output.waitForExistence(timeout: 5), "The job must echo the supplied input and accept the notification.")
        XCTAssertTrue(permissionGranted, "The host must have notification authorization.")
        XCTAssertTrue(displayed, "The system did not display this job's notification.")
        #endif
    }

    private func replace(_ field: XCUIElement, with text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) throws {
        for _ in 0..<15 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        for _ in 0..<15 {
            if element.exists && element.isHittable { return }
            app.swipeDown()
        }
        throw DeviceTestError.elementUnavailable
    }

    private func settled(_ toggle: XCUIElement) throws -> Bool {
        let predicate = NSPredicate(format: "label IN %@", ["Connect", "Disconnect"])
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: toggle)
        guard XCTWaiter.wait(for: [expectation], timeout: 15) == .completed else {
            throw DeviceTestError.unsettledVPN
        }
        return toggle.label == "Disconnect"
    }

    private func waitForToggle(_ toggle: XCUIElement, connected: Bool) throws {
        let label = connected ? "Disconnect" : "Connect"
        let predicate = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: toggle)
        guard XCTWaiter.wait(for: [expectation], timeout: 60) == .completed else {
            throw DeviceTestError.unsettledVPN
        }
    }

    private enum DeviceTestError: Error {
        case elementUnavailable
        case unsettledVPN
    }
}
