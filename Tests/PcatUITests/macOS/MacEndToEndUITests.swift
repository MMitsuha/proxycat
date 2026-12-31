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
        XCTAssertTrue(main.descendants(matching: .any)["mitmLogs.disconnected"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(main.staticTexts["Connect the VPN to view HTTPS activity."].exists)
        XCTAssertFalse(main.buttons["Start Capture"].exists)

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
        XCTAssertTrue(main.buttons["diagnostics.impact"].exists)
        XCTAssertTrue(main.buttons["diagnostics.modules"].exists)

        // Keep Settings in front while toggling and observe the dashboard behind it.
        main.staticTexts["tab.dashboard"].click()
        XCTAssertTrue(main.descendants(matching: .any)["dashboard.status"].waitForExistence(timeout: 5))

        // Open Settings window, record initial toggles, and verify cross-view reactivity + persistence.
        let settings = openSettingsWindow(in: app)
        XCTAssertTrue(settings.buttons["settings.modules"].waitForExistence(timeout: 5))
        XCTAssertTrue(settings.buttons["settings.mitmCertificate"].exists)
        XCTAssertTrue(settings.descendants(matching: .any)["settings.version"].firstMatch.exists)
        let advancedRow = settings.buttons["settings.advanced"]
        XCTAssertTrue(advancedRow.exists)
        advancedRow.click()
        let advancedWindow = app.windows.containing(.button, identifier: "settings.networkDiagnostics").firstMatch
        XCTAssertTrue(advancedWindow.waitForExistence(timeout: 5))
        XCTAssertTrue(
            advancedWindow.staticTexts.matching(
                NSPredicate(format: "value ==[c] %@ OR label ==[c] %@", "meow-rs", "meow-rs")
            ).firstMatch.exists
        )
        let advancedBack = advancedWindow.toolbars.buttons["Back"].firstMatch
        XCTAssertTrue(advancedBack.waitForExistence(timeout: 5))
        advancedBack.click()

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

    // MARK: - Surge modules & profile scope journey

    func testModulesAndMitmConfigurationJourney() throws {
        let app = launchEnglish()
        let main = app.windows["main"]
        main.staticTexts["tab.profiles"].click()

        let originalActiveID = activeProfileIdentifier(in: main)
        let suffix = String(UUID().uuidString.prefix(8))
        let profileName = "MacSurge " + suffix
        let scopedModuleName = "MacScoped " + suffix
        let globalModuleName = "MacGlobal " + suffix
        let scopedHost = "mac-scoped-\(suffix).example.test"
        let globalHost = "mac-global-\(suffix).example.test"

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            let window = app.windows["main"]
            guard window.waitForExistence(timeout: 10) else { return }
            window.staticTexts["tab.profiles"].click()
            let modulesLink = window.buttons["profiles.modules"]
            if modulesLink.waitForExistence(timeout: 5) {
                modulesLink.click()
                Self.deleteModule(named: scopedModuleName, in: app, window: window)
                Self.deleteModule(named: globalModuleName, in: app, window: window)
            }
            window.staticTexts["tab.profiles"].click()
            Self.restoreActiveProfile(id: originalActiveID, in: window)
            Self.deleteProfile(named: profileName, in: app, window: window)
        }

        // Legacy MITM YAML and reserved keys must be rejected.
        main.menuButtons["profiles.add"].click()
        app.menuItems["New / Paste YAML"].firstMatch.click()
        replaceText(in: main.textFields["profileEditor.name"], with: "Rejected " + suffix)
        replaceText(
            in: profileYAMLEditor(in: main),
            with: "mode: rule\nmitm:\n  enable: false\nrules:\n- MATCH,DIRECT"
        )
        let saveProfile = main.sheets.buttons["Save"].firstMatch
        saveProfile.click()
        dismissMacAlert(containing: "Import HTTPS rules separately as Surge modules", in: app, window: main)
        replaceText(
            in: profileYAMLEditor(in: main),
            with: "mode: rule\nmitm:\nrules:\n- MATCH,DIRECT"
        )
        let saveReady = expectation(for: NSPredicate(format: "isEnabled == YES"), evaluatedWith: saveProfile)
        wait(for: [saveReady], timeout: 5)
        saveProfile.click()
        dismissMacAlert(containing: "Import HTTPS rules separately as Surge modules", in: app, window: main)
        main.sheets.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(main.sheets.firstMatch.waitForNonExistence(timeout: 5))

        let yaml = """
        mode: rule
        rules:
        - MATCH,DIRECT
        """
        let row = createProfile(named: profileName, yaml: yaml, in: app, window: main)
        activateProfile(row)

        // Open profile-scoped Surge Modules via the active profile shortcut.
        let modulesShortcut = main.buttons["profile.quick.modules"]
        XCTAssertTrue(modulesShortcut.waitForExistence(timeout: 5))
        modulesShortcut.click()
        XCTAssertTrue(main.menuButtons["modules.add"].waitForExistence(timeout: 10))

        // Reject iOS-only module (#!system=iOS on macOS) and unsupported [Script] section.
        chooseModuleAction("New / Paste Module", in: app, container: main)
        let nameField = main.textFields["module.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        let sourceEditor = moduleSourceEditor(in: main)
        replaceText(in: sourceEditor, with: "#!system=iOS\n[Rule]\nDOMAIN,ios-only.example.test,DIRECT")
        main.buttons["module.validate"].click()
        dismissMacAlert(containing: "targets another platform", in: app, window: main)

        replaceText(in: sourceEditor, with: "[Script]\ndemo = type=cron, script-path=demo.js")
        main.buttons["module.validate"].click()
        dismissMacAlert(containing: "script execution is unavailable", in: app, window: main)

        // Save an enabled profile-scoped [Rule] module after explicit policy approval and review.
        let scopedRule = "DOMAIN,\(scopedHost),REJECT"
        replaceText(in: nameField, with: scopedModuleName)
        replaceText(in: sourceEditor, with: "#!arguments=host:\(scopedHost)\n[Rule]\nDOMAIN,{{{host}}},REJECT")
        main.buttons["module.validate"].click()

        let allowPolicy = waitForToggle("module.allowPolicy", in: main)
        XCTAssertFalse(boolValue(allowPolicy))
        XCTAssertTrue(main.textFields["module.parameter.host"].waitForExistence(timeout: 5))

        let editorEnabled = waitForToggle("module.enabled", in: main)
        Self.setToggle(editorEnabled, to: true)
        Self.setToggle(allowPolicy, to: true)
        main.buttons["module.save"].click()
        approveMacReviewSheet(expecting: [profileName, scopedRule], in: main)

        let scopedRow = main.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", scopedModuleName)
        ).firstMatch
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 10))
        let scopedID = scopedRow.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertTrue(boolValue(waitForToggle("modules.enabled.\(scopedID)", in: main)))
        let doneButton = main.sheets.buttons["Done"].firstMatch
        XCTAssertTrue(doneButton.waitForExistence(timeout: 5))
        doneButton.click()
        XCTAssertTrue(main.sheets.firstMatch.waitForNonExistence(timeout: 5))

        // Open global Modules, verify HTTPS gating without trusted CA, and add a global [Rule] module.
        main.buttons["profiles.modules"].click()
        XCTAssertTrue(main.menuButtons["modules.add"].waitForExistence(timeout: 5))

        chooseModuleAction("Surge Example", in: app, container: main)
        let allowHTTPS = waitForToggle("module.allowHTTPS", in: main)
        XCTAssertFalse(boolValue(allowHTTPS))
        Self.setToggle(waitForToggle("module.enabled", in: main), to: true)
        Self.setToggle(allowHTTPS, to: true)
        main.buttons["module.save"].click()
        dismissMacAlert(containing: "Install and trust the local MITM certificate first.", in: app, window: main)
        main.sheets.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(main.sheets.firstMatch.waitForNonExistence(timeout: 5))

        let globalRule = "DOMAIN,\(globalHost),DIRECT"
        chooseModuleAction("New / Paste Module", in: app, container: main)
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        replaceText(in: nameField, with: globalModuleName)
        replaceText(in: moduleSourceEditor(in: main), with: "[Rule]\n\(globalRule)")
        main.buttons["module.validate"].click()
        let globalAllowPolicy = waitForToggle("module.allowPolicy", in: main)
        Self.setToggle(waitForToggle("module.enabled", in: main), to: true)
        Self.setToggle(globalAllowPolicy, to: true)
        main.buttons["module.save"].click()
        approveMacReviewSheet(expecting: ["All Profiles", globalRule], in: main)

        let globalRow = main.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", globalModuleName)
        ).firstMatch
        XCTAssertTrue(globalRow.waitForExistence(timeout: 10))
        let globalID = globalRow.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertTrue(boolValue(waitForToggle("modules.enabled.\(globalID)", in: main)))

        // Verify Module Permissions & Impact lists global modules ahead of profile-scoped modules.
        main.buttons["modules.impact"].click()
        let globalImpact = main.staticTexts[globalModuleName]
        let scopedImpact = main.staticTexts[scopedModuleName]
        XCTAssertTrue(globalImpact.waitForExistence(timeout: 8))
        XCTAssertTrue(scopedImpact.waitForExistence(timeout: 8))
        XCTAssertLessThan(globalImpact.frame.minY, scopedImpact.frame.minY)

        // Relaunch and confirm both global and profile-scoped Surge modules persisted enabled.
        app.terminate()
        app.launch()
        let relaunched = app.windows["main"]
        XCTAssertTrue(relaunched.waitForExistence(timeout: 10))
        relaunched.staticTexts["tab.profiles"].click()
        XCTAssertTrue(relaunched.buttons["profile.quick.modules"].waitForExistence(timeout: 5))
        relaunched.buttons["profile.quick.modules"].click()
        let persistedScoped = relaunched.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", scopedModuleName)
        ).firstMatch
        XCTAssertTrue(persistedScoped.waitForExistence(timeout: 8))
        XCTAssertTrue(boolValue(toggleControl("modules.enabled.\(scopedID)", in: relaunched)))
        relaunched.sheets.buttons["Done"].firstMatch.click()

        relaunched.buttons["profiles.modules"].click()
        let persistedGlobal = relaunched.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", globalModuleName)
        ).firstMatch
        XCTAssertTrue(persistedGlobal.waitForExistence(timeout: 8))
        XCTAssertTrue(boolValue(toggleControl("modules.enabled.\(globalID)", in: relaunched)))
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

    private func waitForToggle(
        _ id: String,
        in container: XCUIElement,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        XCTAssertTrue(
            container.descendants(matching: .any)[id].firstMatch.waitForExistence(timeout: timeout),
            "Missing toggle: \(id)",
            file: file,
            line: line
        )
        return Self.toggleControl(id, in: container)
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

    private func moduleSourceEditor(in window: XCUIElement) -> XCUIElement {
        let direct = window.textViews["module.source"]
        if direct.exists { return direct }
        let scroll = window.scrollViews["module.source"]
        if scroll.exists { return scroll.textViews.firstMatch }
        let sheet = window.sheets.containing(.textField, identifier: "module.name").firstMatch
        if sheet.exists { return sheet.textViews.firstMatch }
        return window.textViews.firstMatch
    }

    private func chooseModuleAction(_ title: String, in app: XCUIApplication, container: XCUIElement) {
        let add = container.menuButtons["modules.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        let inlineButton = container.buttons[title].firstMatch
        if inlineButton.exists {
            inlineButton.click()
            return
        }
        add.click()
        let item = app.menuItems[title].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()
    }

    private func approveMacReviewSheet(
        expecting expectedTexts: [String] = [],
        in window: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let windowApply = window.buttons["module.apply"]
        XCTAssertTrue(
            windowApply.waitForExistence(timeout: 10),
            "Review sheet Apply button did not appear",
            file: file,
            line: line
        )
        let matchingSheets = window.sheets
            .containing(.button, identifier: "module.apply")
            .allElementsBoundByIndex
        let reviewSheet = matchingSheets.last(where: { $0.exists && $0.sheets.count == 0 })
            ?? matchingSheets.last
            ?? window.sheets.containing(.button, identifier: "module.apply").firstMatch
        XCTAssertTrue(
            reviewSheet.waitForExistence(timeout: 5),
            "Review sheet did not appear",
            file: file,
            line: line
        )
        let apply = reviewSheet.buttons["module.apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5), "Review sheet Apply button did not appear", file: file, line: line)
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == YES"),
            object: apply
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, file: file, line: line)
        for text in expectedTexts {
            let label = reviewSheet.staticTexts.matching(
                NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", text, text)
            ).firstMatch
            XCTAssertTrue(label.waitForExistence(timeout: 5), "Missing review text: \(text)", file: file, line: line)
        }
        apply.click()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 10), file: file, line: line)
        XCTAssertTrue(window.textFields["module.name"].waitForNonExistence(timeout: 10), file: file, line: line)
    }

    private func dismissMacAlert(
        containing substring: String,
        in app: XCUIApplication,
        window: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let messagePredicate = NSPredicate(
            format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@",
            substring,
            substring
        )
        let deadline = Date().addingTimeInterval(10)
        var alertContainer: XCUIElement?
        while Date() < deadline {
            let leafSheets = window.sheets.allElementsBoundByIndex.reversed().filter { $0.sheets.count == 0 }
            let candidates = leafSheets + app.dialogs.allElementsBoundByIndex
            if let match = candidates.first(where: { container in
                container.exists
                    && container.buttons["OK"].firstMatch.exists
                    && container.staticTexts.matching(messagePredicate).firstMatch.exists
            }) {
                alertContainer = match
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        guard let container = alertContainer else {
            XCTFail("Expected alert containing '\(substring)'", file: file, line: line)
            return
        }
        let ok = container.buttons["OK"].firstMatch
        XCTAssertTrue(ok.waitForExistence(timeout: 3), file: file, line: line)
        ok.click()
        XCTAssertTrue(ok.waitForNonExistence(timeout: 5), "Alert OK button did not dismiss", file: file, line: line)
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
        let id = row.identifier.replacingOccurrences(of: "modules.row.", with: "")
        let menu = window.menuButtons["modules.menu.\(id)"]
        if menu.waitForExistence(timeout: 3) {
            menu.click()
        } else {
            row.rightClick()
        }
        let deleteItem = app.menuItems["Delete"].firstMatch
        if deleteItem.waitForExistence(timeout: 3) {
            deleteItem.click()
            let confirm = window.sheets.buttons["Delete"].firstMatch
            if confirm.waitForExistence(timeout: 3) { confirm.click() }
            if !row.waitForNonExistence(timeout: 3) {
                let apply = window.buttons["module.apply"]
                if apply.waitForExistence(timeout: 5) {
                    let ready = XCTNSPredicateExpectation(
                        predicate: NSPredicate(format: "isEnabled == YES"),
                        object: apply
                    )
                    if XCTWaiter.wait(for: [ready], timeout: 10) == .completed {
                        apply.click()
                    }
                }
                _ = row.waitForNonExistence(timeout: 8)
            }
        }
    }
}
