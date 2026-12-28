import XCTest

/// Deterministic offline macOS end-to-end journeys spanning sidebar
/// navigation, Settings window cross-view reactivity, profile YAML & node
/// editing, Config Doctor, offline Rule Test, MITM configuration, and Modules.
@MainActor
final class MacEndToEndUITests: XCTestCase {
    // MARK: - Sidebar navigation & Settings persistence

    func testSidebarNavigationAndSettingsPersistence() throws {
        let app = launchEnglish()
        let main = app.windows["main"]

        // Traverse every sidebar destination and verify key controls render.
        main.staticTexts["tab.dashboard"].click()
        XCTAssertTrue(main.descendants(matching: .any)["dashboard.status"].waitForExistence(timeout: 5))
        XCTAssertTrue(main.descendants(matching: .any)["dashboard.traffic"].exists)
        XCTAssertTrue(main.descendants(matching: .any)["dashboard.memory"].exists)

        main.staticTexts["tab.profiles"].click()
        XCTAssertTrue(main.menuButtons["profiles.add"].waitForExistence(timeout: 5))

        main.staticTexts["tab.logs"].click()
        XCTAssertTrue(main.buttons["logs.pause"].waitForExistence(timeout: 5))
        XCTAssertTrue(main.buttons["logs.saved"].exists)
        main.buttons["logs.mitm"].click()
        XCTAssertTrue(main.buttons["mitmLogs.clear"].waitForExistence(timeout: 5))

        main.staticTexts["tab.statistics"].click()
        XCTAssertTrue(main.descendants(matching: .any)["statistics.range"].waitForExistence(timeout: 5))
        let hourly = main.radioButtons["Hourly Traffic"].firstMatch
        if hourly.waitForExistence(timeout: 3) {
            hourly.click()
            let daily = main.radioButtons["Daily Traffic"].firstMatch
            if daily.exists { daily.click() }
        }

        main.staticTexts["tab.diagnostics"].click()
        XCTAssertTrue(main.buttons["diagnostics.run"].waitForExistence(timeout: 5))
        XCTAssertTrue(main.buttons["diagnostics.doctor"].exists)
        XCTAssertTrue(main.buttons["diagnostics.rules"].exists)
        XCTAssertTrue(main.buttons["diagnostics.modules"].exists)

        // Keep Settings in front while toggling and observe the dashboard behind it.
        main.staticTexts["tab.dashboard"].click()
        XCTAssertTrue(main.descendants(matching: .any)["dashboard.status"].waitForExistence(timeout: 5))

        // Open Settings window, record initial toggles, and verify cross-view reactivity + persistence.
        let settings = openSettingsWindow(in: app)
        let disableWeb = toggleControl("settings.disableExternalController", in: settings)
        XCTAssertTrue(disableWeb.waitForExistence(timeout: 5))
        let originalDisableWeb = boolValue(disableWeb)

        let latencyRow = settings.buttons["settings.latency"]
        XCTAssertTrue(latencyRow.waitForExistence(timeout: 5))
        latencyRow.click()
        // The root window query depends on the Appearance button, which disappears on navigation.
        let latencySettings = Self.latencySettingsWindow(in: app)
        let websiteLatency = toggleControl("settings.websiteLatencyTest", in: latencySettings)
        XCTAssertTrue(websiteLatency.waitForExistence(timeout: 5))
        let originalWebsiteLatency = boolValue(websiteLatency)

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard app.windows["main"].waitForExistence(timeout: 10) else { return }
            let settingsWindow = Self.openSettingsWindow(in: app)
            let webToggle = Self.toggleControl("settings.disableExternalController", in: settingsWindow)
            if webToggle.waitForExistence(timeout: 5) {
                Self.setToggle(webToggle, to: originalDisableWeb)
            }
            let latButton = settingsWindow.buttons["settings.latency"]
            if latButton.waitForExistence(timeout: 5) {
                latButton.click()
                let siteToggle = Self.toggleControl("settings.websiteLatencyTest", in: Self.latencySettingsWindow(in: app))
                if siteToggle.waitForExistence(timeout: 5) {
                    Self.setToggle(siteToggle, to: originalWebsiteLatency)
                }
            }
        }

        // Turning Website Latency Test off removes the card from Dashboard immediately.
        let latencyCard = main.descendants(matching: .any)["dashboard.latency"].firstMatch
        let interval = latencySettings.descendants(matching: .any)["settings.websiteLatencyInterval"].firstMatch
        Self.setToggle(websiteLatency, to: false)
        XCTAssertTrue(latencyCard.waitForNonExistence(timeout: 5))
        XCTAssertTrue(interval.waitForNonExistence(timeout: 5))

        Self.setToggle(websiteLatency, to: true)
        XCTAssertTrue(latencyCard.waitForExistence(timeout: 5))
        XCTAssertTrue(interval.waitForExistence(timeout: 5))

        // Return to Settings root, toggle Disable Web Controller, and confirm persistence across relaunch.
        let back = latencySettings.toolbars.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.click()
        XCTAssertTrue(disableWeb.waitForExistence(timeout: 5))
        let toggledDisableWeb = !originalDisableWeb
        Self.setToggle(disableWeb, to: toggledDisableWeb)

        app.terminate()
        app.launch()
        XCTAssertTrue(app.windows["main"].waitForExistence(timeout: 10))
        let reopenedSettings = openSettingsWindow(in: app)
        let persistedDisableWeb = toggleControl("settings.disableExternalController", in: reopenedSettings)
        XCTAssertTrue(persistedDisableWeb.waitForExistence(timeout: 5))
        XCTAssertEqual(boolValue(persistedDisableWeb), toggledDisableWeb)
    }

    // MARK: - Profile lifecycle journey

    func testProfileLifecycleWithNodesDoctorAndRuleTest() throws {
        let app = launchEnglish()
        let main = app.windows["main"]
        main.staticTexts["tab.profiles"].click()

        let originalActiveID = activeProfileIdentifier(in: main)
        let profileName = "MacE2E " + UUID().uuidString.prefix(8)

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            let window = app.windows["main"]
            guard window.waitForExistence(timeout: 10) else { return }
            window.staticTexts["tab.profiles"].click()
            Self.restoreActiveProfile(id: originalActiveID, in: window)
            Self.deleteProfile(named: profileName, in: app, window: window)
        }

        let yaml = """
        mode: rule
        proxies:
        - name: Alpha
          type: ss
          server: alpha.example
          port: 8388
          cipher: aes-256-gcm
          password: secret
        proxy-groups:
        - name: Proxy
          type: select
          proxies: [Alpha, DIRECT]
        rules:
        - DOMAIN-SUFFIX,e2e.example,Proxy
        - DOMAIN-SUFFIX,direct.example,DIRECT
        - MATCH,Proxy
        """
        let row = createProfile(named: profileName, yaml: yaml, in: app, window: main)
        activateProfile(row)

        // Dashboard reflects the newly active profile.
        main.staticTexts["tab.dashboard"].click()
        XCTAssertTrue(main.staticTexts[profileName].waitForExistence(timeout: 5))

        // Add a second node via Manage Nodes and inspect the resulting YAML.
        main.staticTexts["tab.profiles"].click()
        let nodesButton = main.buttons["profile.quick.nodes"]
        XCTAssertTrue(nodesButton.waitForExistence(timeout: 5))
        nodesButton.click()
        XCTAssertTrue(main.buttons["profileNode.Alpha"].waitForExistence(timeout: 10))

        main.buttons["Add Node"].firstMatch.click()
        replaceText(in: main.textFields["node.field.name"], with: "Beta")
        replaceText(in: main.textFields["node.field.server"], with: "beta.example")
        replaceText(in: main.textFields["node.field.port"], with: "443")
        replaceText(in: main.secureTextFields["node.field.password"], with: "pass2")
        main.sheets.buttons["Save"].firstMatch.click()

        XCTAssertTrue(main.buttons["profileNode.Beta"].waitForExistence(timeout: 10))
        main.sheets.buttons["Done"].firstMatch.click()

        let editButton = main.buttons["profile.quick.edit"]
        XCTAssertTrue(editButton.waitForExistence(timeout: 5))
        editButton.click()
        let yamlEditor = profileYAMLEditor(in: main)
        XCTAssertTrue(yamlEditor.waitForExistence(timeout: 10))
        let hasBoth = expectation(
            for: NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "alpha.example", "beta.example"),
            evaluatedWith: yamlEditor
        )
        wait(for: [hasBoth], timeout: 10)
        main.sheets.buttons["Cancel"].firstMatch.click()

        // Verify Config Doctor and Rule Test from Network Diagnostics sidebar item.
        main.staticTexts["tab.diagnostics"].click()
        let doctorButton = main.buttons["diagnostics.doctor"]
        XCTAssertTrue(doctorButton.waitForExistence(timeout: 5))
        doctorButton.click()
        let refreshDoctor = main.buttons["profileDoctor.refresh"]
        XCTAssertTrue(refreshDoctor.waitForExistence(timeout: 5))
        let doctorReady = expectation(for: NSPredicate(format: "isEnabled == YES"), evaluatedWith: refreshDoctor)
        wait(for: [doctorReady], timeout: 10)
        XCTAssertTrue(main.descendants(matching: .any)["profileDoctor.clear"].waitForExistence(timeout: 5))

        // Reselecting the active sidebar item preserves its navigation stack.
        let back = main.toolbars.buttons["Back"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.click()
        let rulesButton = main.buttons["diagnostics.rules"]
        XCTAssertTrue(rulesButton.waitForExistence(timeout: 5))
        rulesButton.click()
        let destination = main.textFields["ruleTest.destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        replaceText(in: destination, with: "api.e2e.example")
        main.buttons["ruleTest.run"].click()
        XCTAssertTrue(main.buttons["ruleTest.save"].waitForExistence(timeout: 10))
        XCTAssertTrue(main.staticTexts["DOMAIN-SUFFIX,e2e.example,Proxy"].waitForExistence(timeout: 5))

        let trace = main.buttons["ruleTest.trace"]
        XCTAssertTrue(trace.waitForExistence(timeout: 5))
        trace.click()
        XCTAssertTrue(main.staticTexts["Matched"].waitForExistence(timeout: 5))

        // Relaunch and verify active profile and both nodes persisted.
        app.terminate()
        app.launch()
        let relaunched = app.windows["main"]
        XCTAssertTrue(relaunched.waitForExistence(timeout: 10))
        relaunched.staticTexts["tab.dashboard"].click()
        XCTAssertTrue(relaunched.staticTexts[profileName].waitForExistence(timeout: 5))
        relaunched.staticTexts["tab.profiles"].click()
        XCTAssertTrue(relaunched.buttons["profile.quick.nodes"].waitForExistence(timeout: 5))
        relaunched.buttons["profile.quick.nodes"].click()
        XCTAssertTrue(relaunched.buttons["profileNode.Alpha"].waitForExistence(timeout: 10))
        XCTAssertTrue(relaunched.buttons["profileNode.Beta"].waitForExistence(timeout: 5))
        relaunched.sheets.buttons["Done"].firstMatch.click()
    }

    // MARK: - Modules & MITM journey

    func testModulesAndMitmConfigurationJourney() throws {
        let app = launchEnglish()
        let main = app.windows["main"]
        main.staticTexts["tab.profiles"].click()

        let originalActiveID = activeProfileIdentifier(in: main)
        let suffix = String(UUID().uuidString.prefix(8))
        let profileName = "MacMITM " + suffix
        let moduleName = "MacMod " + suffix

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            let window = app.windows["main"]
            guard window.waitForExistence(timeout: 10) else { return }
            window.staticTexts["tab.profiles"].click()
            let modulesLink = window.buttons["profiles.modules"]
            if modulesLink.waitForExistence(timeout: 5) {
                modulesLink.click()
                Self.deleteModule(named: moduleName, in: app, window: window)
            }
            window.staticTexts["tab.profiles"].click()
            Self.restoreActiveProfile(id: originalActiveID, in: window)
            Self.deleteProfile(named: profileName, in: app, window: window)
        }

        let yaml = """
        mode: rule
        rules:
        - MATCH,DIRECT
        """
        let row = createProfile(named: profileName, yaml: yaml, in: app, window: main)
        activateProfile(row)

        // Configure MITM on the active profile.
        let mitmButton = main.buttons["profile.quick.mitm"]
        XCTAssertTrue(mitmButton.waitForExistence(timeout: 5))
        mitmButton.click()
        XCTAssertTrue(main.buttons["mitm.ports"].waitForExistence(timeout: 10))

        main.buttons["mitm.domains"].click()
        replaceText(in: main.textViews["mitm.scope.input"], with: "+.mac-e2e.example")
        main.sheets.buttons["Done"].firstMatch.click()

        main.buttons["mitm.ports"].click()
        replaceText(in: main.textViews["mitm.scope.input"], with: "443, 8443")
        main.sheets.buttons["Done"].firstMatch.click()

        let mitmEnabled = toggleControl("mitm.enabled", in: main)
        Self.setToggle(mitmEnabled, to: true)

        main.buttons["mitm.addRule"].click()
        replaceText(in: main.textFields["mitm.rule.author"], with: "Mac Suite")
        replaceText(in: main.descendants(matching: .any)["mitm.rule.description"], with: "Block mac endpoint")
        replaceText(in: main.descendants(matching: .any)["mitm.rule.url"], with: "^https://mac-e2e\\.example/demo")
        let saveRule = main.buttons["mitm.rule.save"]
        XCTAssertTrue(saveRule.waitForExistence(timeout: 5))
        let ruleValid = expectation(for: NSPredicate(format: "isEnabled == YES"), evaluatedWith: saveRule)
        wait(for: [ruleValid], timeout: 5)
        saveRule.click()
        XCTAssertTrue(main.textFields["mitm.rule.author"].waitForNonExistence(timeout: 5))

        let firstRule = main.buttons["mitm.rule.1"]
        XCTAssertTrue(firstRule.waitForExistence(timeout: 5))
        main.sheets.buttons["Save"].firstMatch.click()
        XCTAssertTrue(mitmButton.waitForExistence(timeout: 10))

        // Add, validate, enable, and test a Module via the debug workbench.
        main.buttons["profiles.modules"].click()
        let addModule = main.menuButtons["modules.add"]
        XCTAssertTrue(addModule.waitForExistence(timeout: 5))
        addModule.click()
        app.menuItems["Local Response"].firstMatch.click()

        replaceText(in: main.textFields["module.name"], with: moduleName)
        main.buttons["module.validate"].click()
        XCTAssertTrue(main.buttons["module.impact"].waitForExistence(timeout: 5))
        main.sheets.buttons["Save"].firstMatch.click()

        let modRow = main.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", moduleName)
        ).firstMatch
        XCTAssertTrue(modRow.waitForExistence(timeout: 10))
        let modID = modRow.identifier.replacingOccurrences(of: "modules.row.", with: "")
        let modToggle = toggleControl("modules.enabled.\(modID)", in: main)
        XCTAssertTrue(modToggle.waitForExistence(timeout: 5))
        Self.setToggle(modToggle, to: true)

        main.buttons["modules.debug"].click()
        let runDebug = main.buttons["moduleDebug.run"]
        XCTAssertTrue(runDebug.waitForExistence(timeout: 5))
        runDebug.click()
        XCTAssertTrue(main.staticTexts["Test completed"].waitForExistence(timeout: 8))
        // Test Results is pushed onto the workbench sheet's navigation stack.
        let backToWorkbench = main.sheets.buttons["Back"].firstMatch
        XCTAssertTrue(backToWorkbench.waitForExistence(timeout: 5))
        backToWorkbench.click()
        let closeWorkbench = main.sheets.buttons["Close"].firstMatch
        XCTAssertTrue(closeWorkbench.waitForExistence(timeout: 5))
        closeWorkbench.click()
        XCTAssertTrue(main.sheets.firstMatch.waitForNonExistence(timeout: 5))

        // Relaunch and confirm both MITM settings and enabled module persisted.
        app.terminate()
        app.launch()
        let relaunched = app.windows["main"]
        XCTAssertTrue(relaunched.waitForExistence(timeout: 10))
        relaunched.staticTexts["tab.profiles"].click()
        XCTAssertTrue(relaunched.buttons["profile.quick.mitm"].waitForExistence(timeout: 5))
        relaunched.buttons["profile.quick.mitm"].click()
        let persistedEnabled = toggleControl("mitm.enabled", in: relaunched)
        XCTAssertTrue(persistedEnabled.waitForExistence(timeout: 10))
        XCTAssertTrue(boolValue(persistedEnabled))
        XCTAssertTrue(relaunched.buttons["mitm.rule.1"].waitForExistence(timeout: 5))
        relaunched.sheets.buttons["Cancel"].firstMatch.click()

        relaunched.buttons["profiles.modules"].click()
        let persistedModRow = relaunched.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", moduleName)
        ).firstMatch
        XCTAssertTrue(persistedModRow.waitForExistence(timeout: 5))
        let persistedModToggle = toggleControl("modules.enabled.\(modID)", in: relaunched)
        XCTAssertTrue(boolValue(persistedModToggle))
    }

    // MARK: - Helpers

    private func launchEnglish() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.windows["main"].waitForExistence(timeout: 10))
        return app
    }

    private func openSettingsWindow(in app: XCUIApplication) -> XCUIElement {
        Self.openSettingsWindow(in: app)
    }

    private static func openSettingsWindow(in app: XCUIApplication) -> XCUIElement {
        app.menuBars.menuBarItems["ProxyCat"].firstMatch.click()
        app.menuItems["Settings…"].firstMatch.click()
        let window = app.windows.containing(.button, identifier: "settings.appearance").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        return window
    }

    private static func latencySettingsWindow(in app: XCUIApplication) -> XCUIElement {
        app.windows.containing(.any, identifier: "settings.websiteLatencyTest").firstMatch
    }

    private func toggleControl(_ id: String, in container: XCUIElement) -> XCUIElement {
        Self.toggleControl(id, in: container)
    }

    private static func toggleControl(_ id: String, in container: XCUIElement) -> XCUIElement {
        let checkBox = container.checkBoxes[id]
        if checkBox.exists { return checkBox }
        let switchControl = container.switches[id]
        if switchControl.exists { return switchControl }
        return container.descendants(matching: .any)[id].firstMatch
    }

    private func boolValue(_ control: XCUIElement) -> Bool {
        Self.boolValue(control)
    }

    private static func boolValue(_ control: XCUIElement) -> Bool {
        if let number = control.value as? NSNumber { return number.boolValue }
        if let text = control.value as? String { return text == "1" || text.lowercased() == "true" }
        return false
    }

    private static func setToggle(_ control: XCUIElement, to enabled: Bool) {
        guard boolValue(control) != enabled else { return }
        control.click()
        let expected: NSNumber = enabled ? 1 : 0
        let predicate = NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            return Self.boolValue(element) == enabled || (element.value as? NSNumber) == expected
        }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
    }

    private func activeProfileIdentifier(in window: XCUIElement) -> String? {
        let selected = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND selected == YES")
        ).firstMatch
        return selected.exists ? selected.identifier : nil
    }

    private func activateProfile(_ row: XCUIElement) {
        for _ in 0..<3 {
            if row.isSelected { return }
            row.click()
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isSelected == YES"),
                object: row
            )
            if XCTWaiter.wait(for: [selected], timeout: 5) == .completed { return }
        }
        XCTAssertTrue(row.isSelected)
    }

    private func createProfile(
        named name: String,
        yaml: String,
        in app: XCUIApplication,
        window: XCUIElement
    ) -> XCUIElement {
        window.menuButtons["profiles.add"].click()
        app.menuItems["New / Paste YAML"].firstMatch.click()
        replaceText(in: window.textFields["profileEditor.name"], with: name)
        replaceText(in: profileYAMLEditor(in: window), with: yaml)
        window.sheets.buttons["Save"].firstMatch.click()
        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        return row
    }

    private func profileYAMLEditor(in window: XCUIElement) -> XCUIElement {
        // SwiftUI identifies the enclosing NSScrollView. The sheet has one editable NSTextView.
        window.sheets.containing(.textField, identifier: "profileEditor.name").textViews.element
    }

    private func replaceText(
        in field: XCUIElement,
        with value: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Missing input: \(field)", file: file, line: line)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value)
    }

    private static func restoreActiveProfile(id: String?, in window: XCUIElement) {
        guard let id else { return }
        let previous = window.descendants(matching: .any).matching(identifier: id).firstMatch
        if previous.waitForExistence(timeout: 5), !previous.isSelected {
            previous.click()
        }
    }

    private static func deleteProfile(named name: String, in app: XCUIApplication, window: XCUIElement) {
        let row = window.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        guard row.waitForExistence(timeout: 5) else { return }
        let id = row.identifier.replacingOccurrences(of: "profile.row.", with: "")
        let actions = window.menuButtons["profile.actions.\(id)"]
        if actions.waitForExistence(timeout: 3) {
            actions.click()
        } else {
            row.rightClick()
        }
        let deleteItem = app.menuItems["Delete"].firstMatch
        if deleteItem.waitForExistence(timeout: 3) {
            deleteItem.click()
            _ = row.waitForNonExistence(timeout: 5)
        }
    }

    private static func deleteModule(named name: String, in app: XCUIApplication, window: XCUIElement) {
        let row = window.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", name)
        ).firstMatch
        guard row.waitForExistence(timeout: 5) else { return }
        row.rightClick()
        let deleteItem = app.menuItems["Delete"].firstMatch
        if deleteItem.waitForExistence(timeout: 3) {
            deleteItem.click()
            let confirm = window.sheets.buttons["Delete"].firstMatch
            if confirm.waitForExistence(timeout: 3) { confirm.click() }
            _ = row.waitForNonExistence(timeout: 5)
        }
    }
}
