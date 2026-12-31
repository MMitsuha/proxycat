import XCTest

/// Deterministic offline end-to-end multi-screen journeys across iOS tabs,
/// YAML/node editors, Config Doctor, Rule Test, Settings, MITM, and Modules.
@MainActor
final class EndToEndJourneyUITests: XCTestCase {
    // MARK: - Profile lifecycle journey

    func testProfileLifecycleJourney() throws {
        let app = launchEnglish()
        let profilesTab = app.tabBars.buttons["Profiles"]
        let dashboardTab = app.tabBars.buttons["Dashboard"]
        Self.selectTab(profilesTab)

        let originalActiveID = activeProfileIdentifier(in: app)
        let profileName = "E2E Profile " + UUID().uuidString.prefix(8)

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard profilesTab.waitForExistence(timeout: 15) else { return }
            Self.selectTab(profilesTab)
            Self.restoreActiveProfile(id: originalActiveID, in: app)
            Self.deleteProfile(named: profileName, in: app)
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
        let row = createProfile(named: profileName, yaml: yaml, in: app)

        // Activate the profile and confirm Dashboard reflects it.
        activateProfile(row, in: app)
        Self.selectTab(dashboardTab)
        let statusCard = app.otherElements["dashboard.status"]
        XCTAssertTrue(statusCard.waitForExistence(timeout: 5))
        let pill = app.staticTexts[profileName]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))

        // Add a second node via Manage Nodes and verify it is written into YAML.
        Self.selectTab(profilesTab)
        let nodesShortcut = app.buttons["profile.quick.nodes"]
        XCTAssertTrue(nodesShortcut.waitForExistence(timeout: 5))
        nodesShortcut.tap()
        XCTAssertTrue(app.buttons["profileNode.Alpha"].waitForExistence(timeout: 10))

        app.buttons["Add Node"].tap()
        app.textFields["node.field.name"].enterFixtureText("Beta")
        app.textFields["node.field.server"].enterFixtureText("beta.example")
        app.textFields["node.field.port"].enterFixtureText("443")
        replaceText(in: app.secureTextFields["node.field.password"], with: "pass2")
        let saveNode = app.navigationBars.buttons["Save"]
        XCTAssertTrue(saveNode.isEnabled)
        saveNode.tap()

        let betaNode = app.buttons["profileNode.Beta"]
        XCTAssertTrue(betaNode.waitForExistence(timeout: 10))
        app.navigationBars.buttons["Done"].tap()

        let editShortcut = app.buttons["profile.quick.edit"]
        XCTAssertTrue(editShortcut.waitForExistence(timeout: 5))
        editShortcut.tap()
        let yamlEditor = app.textViews["profileEditor.yaml"]
        XCTAssertTrue(yamlEditor.waitForExistence(timeout: 10))
        let hasBothNodes = expectation(
            for: NSPredicate(format: "value CONTAINS %@ AND value CONTAINS %@", "alpha.example", "beta.example"),
            evaluatedWith: yamlEditor
        )
        wait(for: [hasBothNodes], timeout: 10)
        app.navigationBars.buttons["Cancel"].tap()

        // Run Config Doctor and offline Rule Test against the newly activated profile.
        Self.selectTab(dashboardTab)
        let diagnosticsButton = app.buttons["dashboard.diagnostics"]
        XCTAssertTrue(diagnosticsButton.waitForExistence(timeout: 5))
        diagnosticsButton.tap()
        XCTAssertTrue(app.navigationBars["Network Diagnostics"].waitForExistence(timeout: 5))

        app.buttons["diagnostics.doctor"].tap()
        let refreshDoctor = app.buttons["profileDoctor.refresh"]
        XCTAssertTrue(refreshDoctor.waitForExistence(timeout: 5))
        let doctorDone = expectation(
            for: NSPredicate(format: "isEnabled == YES"),
            evaluatedWith: refreshDoctor
        )
        wait(for: [doctorDone], timeout: 10)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", profileName)).firstMatch.exists
            || app.buttons["profileDoctor.profile"].label.contains(profileName))
        XCTAssertTrue(app.descendants(matching: .any)["profileDoctor.clear"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        let rulesEntry = app.buttons["diagnostics.rules"]
        XCTAssertTrue(rulesEntry.waitForExistence(timeout: 5))
        rulesEntry.tap()
        let destination = app.textFields["ruleTest.destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        replaceText(in: destination, with: "api.e2e.example\n")
        XCTAssertTrue(app.buttons["ruleTest.save"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["DOMAIN-SUFFIX,e2e.example,Proxy"].waitForExistence(timeout: 5))

        let traceButton = app.buttons["ruleTest.trace"]
        XCTAssertTrue(traceButton.waitForExistence(timeout: 5))
        traceButton.tap()
        XCTAssertTrue(app.navigationBars["Rule Trace"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Matched"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        replaceText(in: destination, with: "direct.example\n")
        XCTAssertTrue(app.staticTexts["DOMAIN-SUFFIX,direct.example,DIRECT"].waitForExistence(timeout: 10))

        // Relaunch and verify active profile selection and edited nodes persisted.
        app.terminate()
        app.launch()
        Self.selectTab(dashboardTab)
        XCTAssertTrue(app.staticTexts[profileName].waitForExistence(timeout: 5))

        Self.selectTab(profilesTab)
        XCTAssertTrue(nodesShortcut.waitForExistence(timeout: 5))
        nodesShortcut.tap()
        XCTAssertTrue(app.buttons["profileNode.Alpha"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["profileNode.Beta"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["Done"].tap()
    }

    // MARK: - Settings & navigation journey

    func testSettingsAndNavigationJourney() throws {
        let app = launchEnglish()
        let dashboardTab = app.tabBars.buttons["Dashboard"]
        let profilesTab = app.tabBars.buttons["Profiles"]
        let logsTab = app.tabBars.buttons["Logs"]
        let settingsTab = app.tabBars.buttons["Settings"]

        // Traverse primary tabs and key secondary screens.
        XCTAssertTrue(dashboardTab.waitForExistence(timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["dashboard.status"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["dashboard.traffic"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["dashboard.memory"].firstMatch.exists)

        Self.selectTab(profilesTab)
        XCTAssertTrue(app.navigationBars.buttons["Add"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["profiles.modules"].waitForExistence(timeout: 5))

        Self.selectTab(logsTab)
        XCTAssertTrue(app.buttons["logs.pause"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["logs.saved"].exists)
        XCTAssertTrue(app.buttons["logs.mitm"].exists)
        app.buttons["logs.saved"].tap()
        XCTAssertTrue(app.buttons["savedLogs.actions"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["logs.mitm"].waitForExistence(timeout: 5))
        app.buttons["logs.mitm"].tap()
        XCTAssertTrue(app.navigationBars["MITM Logs"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["mitmLogs.disconnected"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Connect the VPN to view HTTPS activity."].exists)
        XCTAssertFalse(app.buttons["Start Capture"].exists)
        app.navigationBars.buttons.firstMatch.tap()

        // Open Latency Test directly from the top of Settings (no scroll needed).
        Self.selectTab(settingsTab)
        let latencyRow = app.buttons["settings.latency"]
        XCTAssertTrue(latencyRow.waitForExistence(timeout: 5))
        latencyRow.tap()
        let autoLatency = app.switches["settings.autoLatencyTest"]
        let websiteLatency = app.switches["settings.websiteLatencyTest"]
        XCTAssertTrue(autoLatency.waitForExistence(timeout: 5))
        XCTAssertTrue(websiteLatency.waitForExistence(timeout: 5))
        let originalAutoLatency = try XCTUnwrap(autoLatency.value as? String)
        let originalWebsiteLatency = try XCTUnwrap(websiteLatency.value as? String)

        let disableWebController = app.switches["settings.disableExternalController"]
        var originalDisableWeb: String?

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard settingsTab.waitForExistence(timeout: 15) else { return }
            Self.selectTab(settingsTab)
            if latencyRow.waitForExistence(timeout: 5) {
                latencyRow.tap()
                if autoLatency.waitForExistence(timeout: 5) {
                    Self.setSwitch(autoLatency, to: originalAutoLatency)
                }
                if websiteLatency.waitForExistence(timeout: 5) {
                    Self.setSwitch(websiteLatency, to: originalWebsiteLatency)
                }
                app.navigationBars.buttons.firstMatch.tap()
            }
            if let originalDisableWeb {
                Self.scrollTo(disableWebController, in: app)
                if disableWebController.exists {
                    Self.setSwitch(disableWebController, to: originalDisableWeb)
                }
            }
        }

        // Toggle Website Latency Test and verify Dashboard reacts immediately.
        Self.setSwitch(websiteLatency, to: "0")
        Self.selectTab(dashboardTab)
        let latencyCard = app.descendants(matching: .any)["dashboard.latency"].firstMatch
        XCTAssertTrue(latencyCard.waitForNonExistence(timeout: 5))

        Self.selectTab(settingsTab)
        Self.setSwitch(websiteLatency, to: "1")
        Self.selectTab(dashboardTab)
        XCTAssertTrue(latencyCard.waitForExistence(timeout: 5))

        // Toggle Auto Latency Test and verify Settings root reflects the updated summary.
        Self.selectTab(settingsTab)
        let toggledAuto = originalAutoLatency == "1" ? "0" : "1"
        Self.setSwitch(autoLatency, to: toggledAuto)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(latencyRow.waitForExistence(timeout: 5))
        let expectedSummary = toggledAuto == "1" ? "Automatic" : "Manual"
        XCTAssertTrue(latencyRow.label.contains(expectedSummary), "Expected \(expectedSummary) in \(latencyRow.label)")

        // Verify Surge Modules & MITM Certificate settings rows without installing any CA.
        let settingsModules = app.buttons["settings.modules"]
        scrollTo(settingsModules, in: app)
        XCTAssertTrue(settingsModules.waitForExistence(timeout: 5))
        let settingsCert = app.buttons["settings.mitmCertificate"]
        scrollTo(settingsCert, in: app)
        settingsCert.tap()
        XCTAssertTrue(app.navigationBars["MITM Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Install Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Refresh Status"].exists)
        app.navigationBars["MITM Certificate"].buttons.firstMatch.tap()

        // Toggle Disable Web Controller, navigate Storage & Diagnostics, and verify persistence on relaunch.
        scrollTo(disableWebController, in: app)
        let currentDisableWeb = try XCTUnwrap(disableWebController.value as? String)
        originalDisableWeb = currentDisableWeb
        let toggledWeb = currentDisableWeb == "1" ? "0" : "1"
        Self.setSwitch(disableWebController, to: toggledWeb)

        let storageRow = app.buttons["settings.storage"]
        scrollTo(storageRow, in: app)
        storageRow.tap()
        XCTAssertTrue(app.staticTexts["Cache size"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        let versionRow = app.descendants(matching: .any)["settings.version"].firstMatch
        scrollTo(versionRow, in: app)
        XCTAssertTrue(versionRow.exists)

        let advancedRow = app.buttons["settings.advanced"]
        scrollTo(advancedRow, in: app)
        advancedRow.tap()
        let diagnosticsLink = app.buttons["settings.networkDiagnostics"]
        XCTAssertTrue(diagnosticsLink.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "meow-rs")).firstMatch.exists)
        diagnosticsLink.tap()
        XCTAssertTrue(app.buttons["diagnostics.run"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        Self.selectTab(settingsTab)
        scrollTo(disableWebController, in: app)
        XCTAssertEqual(disableWebController.value as? String, toggledWeb)
    }

    // MARK: - Surge modules & profile scope journey

    func testModulesAndMitmConfigJourney() throws {
        let app = launchEnglish()
        let dashboardTab = app.tabBars.buttons["Dashboard"]
        let profilesTab = app.tabBars.buttons["Profiles"]
        Self.selectTab(profilesTab)

        let originalActiveID = activeProfileIdentifier(in: app)
        let suffix = String(UUID().uuidString.prefix(8))
        let profileName = "E2E Surge " + suffix
        let globalModuleName = "E2E Global " + suffix
        let scopedModuleName = "E2E Scoped " + suffix
        let globalHost = "global-\(suffix).example.test"
        let scopedHost = "scoped-\(suffix).example.test"

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard profilesTab.waitForExistence(timeout: 15) else { return }
            Self.selectTab(profilesTab)
            let modulesLink = app.buttons["profiles.modules"]
            if modulesLink.waitForExistence(timeout: 5) {
                modulesLink.tap()
                for name in [scopedModuleName, globalModuleName] {
                    let modRow = app.buttons.matching(
                        NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", name)
                    ).firstMatch
                    if modRow.waitForExistence(timeout: 3) {
                        app.deleteTestModule(modRow, named: name)
                    }
                }
                app.navigationBars.buttons.firstMatch.tap()
            }
            Self.restoreActiveProfile(id: originalActiveID, in: app)
            Self.deleteProfile(named: profileName, in: app)
        }

        let yaml = """
        mode: rule
        rules:
        - MATCH,DIRECT
        """
        let row = createProfile(named: profileName, yaml: yaml, in: app)
        activateProfile(row, in: app)

        // Add and enable a global Surge [Rule] module via Profiles -> Modules.
        let globalRule = "DOMAIN,\(globalHost),REJECT"
        app.buttons["profiles.modules"].tap()
        app.chooseModuleAction("New / Paste Module")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        app.textFields["module.name"].enterFixtureText(globalModuleName)
        app.textViews["module.source"].enterFixtureText(
            "#!arguments=target:\(globalHost)\n[Rule]\nDOMAIN,{{{target}}},REJECT"
        )
        let validateButton = app.buttons["module.validate"]
        app.scrollModuleView(to: validateButton)
        validateButton.tap()
        let allowPolicy = app.switches["module.allowPolicy"]
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        app.setModuleSwitch(allowPolicy, to: "1")
        let editorEnabled = app.switches["module.enabled"]
        app.scrollModuleView(to: editorEnabled, towardTop: true)
        app.setModuleSwitch(editorEnabled, to: "1")
        app.buttons["module.save"].tap()
        app.approveModuleReviewSheet(expecting: ["All Profiles", globalRule])

        let globalRow = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", globalModuleName)
        ).firstMatch
        XCTAssertTrue(globalRow.waitForExistence(timeout: 8))
        let globalID = globalRow.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertEqual(app.switches["modules.enabled.\(globalID)"].value as? String, "1")
        app.navigationBars["Surge Modules"].buttons.firstMatch.tap()

        // Open active profile's scoped Surge Modules via the quick shortcut.
        let modulesShortcut = app.buttons["profile.quick.modules"]
        XCTAssertTrue(modulesShortcut.waitForExistence(timeout: 5))
        modulesShortcut.tap()
        XCTAssertTrue(app.navigationBars["Surge Modules"].waitForExistence(timeout: 10))

        // Verify MITM Certificate screen is reachable read-only from Surge Modules.
        let certLink = app.waitForHittableMatch(
            in: app.buttons.matching(NSPredicate(format: "label == %@", "MITM Certificate")),
            timeout: 8,
            description: "MITM Certificate link"
        )
        certLink.tap()
        XCTAssertTrue(app.navigationBars["MITM Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Install Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Refresh Status"].exists)
        app.navigationBars["MITM Certificate"].buttons.firstMatch.tap()

        let scopedRule = "DOMAIN,\(scopedHost),REJECT"
        app.chooseModuleAction("New / Paste Module")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        app.textFields["module.name"].enterFixtureText(scopedModuleName)
        app.textViews["module.source"].enterFixtureText("[Rule]\n\(scopedRule)")
        app.scrollModuleView(to: validateButton)
        validateButton.tap()
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        app.setModuleSwitch(allowPolicy, to: "1")
        app.scrollModuleView(to: editorEnabled, towardTop: true)
        app.setModuleSwitch(editorEnabled, to: "1")
        app.buttons["module.save"].tap()
        app.approveModuleReviewSheet(expecting: [profileName, globalRule, scopedRule])

        let scopedRow = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", scopedModuleName)
        ).firstMatch
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 8))
        let scopedID = scopedRow.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertEqual(app.switches["modules.enabled.\(scopedID)"].value as? String, "1")

        // Verify Module Permissions & Impact lists global modules before profile-scoped modules.
        let impactEntry = app.buttons["modules.impact"]
        app.scrollModuleView(to: impactEntry)
        impactEntry.tap()
        XCTAssertTrue(app.navigationBars["Module Permissions & Impact"].waitForExistence(timeout: 5))
        let globalOrder = app.waitForHittableMatch(
            in: app.staticTexts.matching(NSPredicate(format: "label == %@", globalModuleName)),
            timeout: 8,
            scroll: false,
            description: "global module in execution order"
        )
        let scopedOrder = app.waitForHittableMatch(
            in: app.staticTexts.matching(NSPredicate(format: "label == %@", scopedModuleName)),
            timeout: 8,
            scroll: false,
            description: "scoped module in execution order"
        )
        XCTAssertLessThan(globalOrder.frame.minY, scopedOrder.frame.minY)
        app.waitForHittableMatch(
            in: app.staticTexts.matching(NSPredicate(format: "label == %@", globalRule)),
            timeout: 8,
            description: "global rule in impact view"
        )
        app.waitForHittableMatch(
            in: app.staticTexts.matching(NSPredicate(format: "label == %@", scopedRule)),
            timeout: 8,
            description: "scoped rule in impact view"
        )
        app.navigationBars["Module Permissions & Impact"].buttons.firstMatch.tap()
        app.navigationBars["Surge Modules"].dismissUsingButton("Done")

        // Enabled Surge [Rule] modules must run ahead of main YAML rules in offline Rule Test.
        Self.selectTab(dashboardTab)
        let diagnosticsButton = app.buttons["dashboard.diagnostics"]
        XCTAssertTrue(diagnosticsButton.waitForExistence(timeout: 5))
        diagnosticsButton.tap()
        let rulesButton = app.buttons["diagnostics.rules"]
        XCTAssertTrue(rulesButton.waitForExistence(timeout: 5))
        rulesButton.tap()
        let destination = app.textFields["ruleTest.destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        replaceText(in: destination, with: "\(scopedHost)\n")
        XCTAssertTrue(app.staticTexts[scopedRule].waitForExistence(timeout: 10))
        let scopedSource = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", scopedModuleName)
        ).firstMatch
        XCTAssertTrue(scopedSource.waitForExistence(timeout: 5))
        // RuleTestView scrolls down to ruleTest.result; scroll back to the input field before re-testing.
        scrollTo(destination, in: app, towardTop: true)
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        replaceText(in: destination, with: "\(globalHost)\n")
        XCTAssertTrue(app.staticTexts[globalRule].waitForExistence(timeout: 10))
        let globalSource = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", globalModuleName)
        ).firstMatch
        XCTAssertTrue(globalSource.waitForExistence(timeout: 5))

        // Relaunch and verify both global and profile-scoped modules persisted enabled.
        app.terminate()
        app.launch()
        Self.selectTab(profilesTab)

        XCTAssertTrue(modulesShortcut.waitForExistence(timeout: 5))
        modulesShortcut.tap()
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(scopedID)"].value as? String, "1")
        app.navigationBars["Surge Modules"].dismissUsingButton("Done")

        XCTAssertTrue(app.buttons["profiles.modules"].waitForExistence(timeout: 5))
        app.buttons["profiles.modules"].tap()
        XCTAssertTrue(globalRow.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(globalID)"].value as? String, "1")
        app.scrollModuleView(to: scopedRow)
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(scopedID)"].value as? String, "1")
    }

    // MARK: - Helpers

    private static func selectTab(_ tab: XCUIElement) {
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        for _ in 0..<3 {
            if tab.isSelected { return }
            tab.tap()
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isSelected == YES"),
                object: tab
            )
            if XCTWaiter.wait(for: [selected], timeout: 3) == .completed { return }
        }
        XCTAssertTrue(tab.isSelected, "Failed to switch to tab \(tab.label)")
    }

    private func launchEnglish() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    private func activeProfileIdentifier(in app: XCUIApplication) -> String? {
        let selected = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND selected == YES")
        ).firstMatch
        return selected.exists ? selected.identifier : nil
    }

    private func activateProfile(_ row: XCUIElement, in app: XCUIApplication) {
        scrollTo(row, in: app)
        for _ in 0..<3 {
            if row.isSelected { return }
            row.tap()
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isSelected == YES"),
                object: row
            )
            if XCTWaiter.wait(for: [selected], timeout: 5) == .completed { return }
        }
        XCTAssertTrue(row.isSelected)
    }

    private func createProfile(named name: String, yaml: String, in app: XCUIApplication) -> XCUIElement {
        app.saveNewProfile(named: name, yaml: yaml)
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        // The list creates rows lazily when other profiles fill the screen.
        scrollTo(row, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "Missing saved profile: \(name)")
        return row
    }

    private func replaceText(in field: XCUIElement, with value: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(value)
    }

    private static func restoreActiveProfile(id: String?, in app: XCUIApplication) {
        guard let id else { return }
        let previous = app.descendants(matching: .any).matching(identifier: id).firstMatch
        scrollTo(previous, in: app)
        if previous.exists && !previous.isSelected {
            previous.tap()
        }
    }

    private static func deleteProfile(named name: String, in app: XCUIApplication) {
        let target = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        scrollTo(target, in: app)
        guard target.exists else { return }
        target.swipeLeft()
        let delete = app.buttons["Delete"]
        if delete.waitForExistence(timeout: 3) {
            delete.tap()
            _ = target.waitForNonExistence(timeout: 5)
        }
    }

    private static func setSwitch(_ toggle: XCUIElement, to value: String) {
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        for _ in 0..<2 {
            if toggle.value as? String == value { return }
            let control = toggle.switches.firstMatch
            if control.exists {
                control.tap()
            } else if toggle.frame.width <= 80 {
                toggle.tap()
            } else {
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            }
            let updated = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value),
                object: toggle
            )
            if XCTWaiter.wait(for: [updated], timeout: 5) == .completed { return }
        }
        XCTAssertEqual(toggle.value as? String, value)
    }

    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        Self.scrollTo(element, in: app, towardTop: towardTop)
    }

    private static func scrollTo(_ element: XCUIElement, in app: XCUIApplication, towardTop: Bool = false) {
        let window = app.windows.firstMatch
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            guard window.exists else { break }
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.35 : 0.72))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: towardTop ? 0.75 : 0.28))
            from.press(forDuration: 0.12, thenDragTo: to)
        }
    }
}
