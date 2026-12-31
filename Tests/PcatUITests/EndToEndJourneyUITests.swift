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
        app.selectTab(profilesTab)

        let originalActiveID = app.activeProfileIdentifier()
        let profileName = "E2E Profile " + UUID().uuidString.prefix(8)

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard profilesTab.waitForExistence(timeout: 15) else { return }
            app.selectTab(profilesTab)
            app.restoreActiveProfile(id: originalActiveID)
            app.deleteProfile(named: profileName)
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
        let row = app.createProfile(named: profileName, yaml: yaml)

        // Activate the profile and confirm Dashboard reflects it.
        app.activateProfile(row)
        app.selectTab(dashboardTab)
        let statusCard = app.otherElements["dashboard.status"]
        XCTAssertTrue(statusCard.waitForExistence(timeout: 5))
        let pill = app.staticTexts[profileName]
        XCTAssertTrue(pill.waitForExistence(timeout: 5))

        // Add a second node via Manage Nodes and verify it is written into YAML.
        app.selectTab(profilesTab)
        let nodesShortcut = app.buttons["profile.quick.nodes"]
        XCTAssertTrue(nodesShortcut.waitForExistence(timeout: 5))
        nodesShortcut.tap()
        XCTAssertTrue(app.buttons["profileNode.Alpha"].waitForExistence(timeout: 10))

        app.buttons["Add Node"].tap()
        app.textFields["node.field.name"].enterFixtureText("Beta")
        app.textFields["node.field.server"].enterFixtureText("beta.example")
        app.textFields["node.field.port"].enterFixtureText("443")
        app.secureTextFields["node.field.password"].replaceText("pass2")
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
        app.selectTab(dashboardTab)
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
        destination.replaceText("api.e2e.example\n")
        XCTAssertTrue(app.buttons["ruleTest.save"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["DOMAIN-SUFFIX,e2e.example,Proxy"].waitForExistence(timeout: 5))

        let traceButton = app.buttons["ruleTest.trace"]
        XCTAssertTrue(traceButton.waitForExistence(timeout: 5))
        traceButton.tap()
        XCTAssertTrue(app.navigationBars["Rule Trace"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Matched"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        destination.replaceText("direct.example\n")
        XCTAssertTrue(app.staticTexts["DOMAIN-SUFFIX,direct.example,DIRECT"].waitForExistence(timeout: 10))

        // Relaunch and verify active profile selection and edited nodes persisted.
        app.terminate()
        app.launch()
        app.selectTab(dashboardTab)
        XCTAssertTrue(app.staticTexts[profileName].waitForExistence(timeout: 5))

        app.selectTab(profilesTab)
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

        app.selectTab(profilesTab)
        XCTAssertTrue(app.navigationBars.buttons["Add"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["profiles.modules"].waitForExistence(timeout: 5))

        app.selectTab(logsTab)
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
        app.selectTab(settingsTab)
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
        @MainActor final class RestoreBox { var disableWeb: String? }
        let restore = RestoreBox()

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard settingsTab.waitForExistence(timeout: 15) else { return }
            app.selectTab(settingsTab)
            if latencyRow.waitForExistence(timeout: 5) {
                latencyRow.tap()
                if autoLatency.waitForExistence(timeout: 5) {
                    app.setSwitch(autoLatency, to: originalAutoLatency, scroll: false)
                }
                if websiteLatency.waitForExistence(timeout: 5) {
                    app.setSwitch(websiteLatency, to: originalWebsiteLatency, scroll: false)
                }
                app.navigationBars.buttons.firstMatch.tap()
            }
            if let originalDisableWeb = restore.disableWeb {
                app.scrollTo(disableWebController)
                if disableWebController.exists {
                    app.setSwitch(disableWebController, to: originalDisableWeb, scroll: false)
                }
            }
        }

        // Toggle Website Latency Test and verify Dashboard reacts immediately.
        app.setSwitch(websiteLatency, to: "0", scroll: false)
        app.selectTab(dashboardTab)
        let latencyCard = app.descendants(matching: .any)["dashboard.latency"].firstMatch
        XCTAssertTrue(latencyCard.waitForNonExistence(timeout: 5))

        app.selectTab(settingsTab)
        app.setSwitch(websiteLatency, to: "1", scroll: false)
        app.selectTab(dashboardTab)
        XCTAssertTrue(latencyCard.waitForExistence(timeout: 5))

        // Toggle Auto Latency Test and verify Settings root reflects the updated summary.
        app.selectTab(settingsTab)
        let toggledAuto = originalAutoLatency == "1" ? "0" : "1"
        app.setSwitch(autoLatency, to: toggledAuto, scroll: false)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(latencyRow.waitForExistence(timeout: 5))
        let expectedSummary = toggledAuto == "1" ? "Automatic" : "Manual"
        XCTAssertTrue(latencyRow.label.contains(expectedSummary), "Expected \(expectedSummary) in \(latencyRow.label)")

        // Verify Surge Modules & MITM Certificate settings rows without installing any CA.
        let settingsModules = app.buttons["settings.modules"]
        app.scrollTo(settingsModules)
        XCTAssertTrue(settingsModules.waitForExistence(timeout: 5))
        let settingsCert = app.buttons["settings.mitmCertificate"]
        app.scrollTo(settingsCert)
        settingsCert.tap()
        XCTAssertTrue(app.navigationBars["MITM Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Install Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Refresh Status"].exists)
        app.navigationBars["MITM Certificate"].buttons.firstMatch.tap()

        // Toggle Disable Web Controller, navigate Storage & Diagnostics, and verify persistence on relaunch.
        app.scrollTo(disableWebController)
        let currentDisableWeb = try XCTUnwrap(disableWebController.value as? String)
        restore.disableWeb = currentDisableWeb
        let toggledWeb = currentDisableWeb == "1" ? "0" : "1"
        app.setSwitch(disableWebController, to: toggledWeb, scroll: false)

        let storageRow = app.buttons["settings.storage"]
        app.scrollTo(storageRow)
        storageRow.tap()
        XCTAssertTrue(app.staticTexts["Cache size"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()

        let versionRow = app.descendants(matching: .any)["settings.version"].firstMatch
        app.scrollTo(versionRow)
        XCTAssertTrue(versionRow.exists)

        let advancedRow = app.buttons["settings.advanced"]
        app.scrollTo(advancedRow)
        advancedRow.tap()
        let diagnosticsLink = app.buttons["settings.networkDiagnostics"]
        XCTAssertTrue(diagnosticsLink.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "meow-rs")).firstMatch.exists)
        diagnosticsLink.tap()
        XCTAssertTrue(app.buttons["diagnostics.run"].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        app.selectTab(settingsTab)
        app.scrollTo(disableWebController)
        XCTAssertEqual(disableWebController.value as? String, toggledWeb)
    }

    // MARK: - Surge modules & profile scope journey

    func testModulesAndMitmConfigJourney() throws {
        let app = launchEnglish()
        let dashboardTab = app.tabBars.buttons["Dashboard"]
        let profilesTab = app.tabBars.buttons["Profiles"]
        app.selectTab(profilesTab)

        let originalActiveID = app.activeProfileIdentifier()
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
            app.selectTab(profilesTab)
            let modulesLink = app.buttons["profiles.modules"]
            if modulesLink.waitForExistence(timeout: 5) {
                modulesLink.tap()
                for name in [scopedModuleName, globalModuleName] {
                    let modRow = app.moduleRow(named: name)
                    if modRow.waitForExistence(timeout: 3) {
                        app.deleteTestModule(modRow, named: name)
                    }
                }
                app.navigationBars.buttons.firstMatch.tap()
            }
            app.restoreActiveProfile(id: originalActiveID)
            app.deleteProfile(named: profileName)
        }

        let yaml = """
        mode: rule
        rules:
        - MATCH,DIRECT
        """
        let row = app.createProfile(named: profileName, yaml: yaml)
        app.activateProfile(row)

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
        app.scrollTo(validateButton)
        validateButton.tap()
        let allowPolicy = app.switches["module.allowPolicy"]
        app.scrollTo(allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        app.setSwitch(allowPolicy, to: "1")
        let editorEnabled = app.switches["module.enabled"]
        app.scrollTo(editorEnabled, towardTop: true)
        app.setSwitch(editorEnabled, to: "1")
        app.buttons["module.save"].tap()
        app.approveModuleReviewSheet(expecting: ["All Profiles", globalRule])

        let globalRow = app.moduleRow(named: globalModuleName)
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
        app.scrollTo(validateButton)
        validateButton.tap()
        app.scrollTo(allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        app.setSwitch(allowPolicy, to: "1")
        app.scrollTo(editorEnabled, towardTop: true)
        app.setSwitch(editorEnabled, to: "1")
        app.buttons["module.save"].tap()
        app.approveModuleReviewSheet(expecting: [profileName, globalRule, scopedRule])

        let scopedRow = app.moduleRow(named: scopedModuleName)
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 8))
        let scopedID = scopedRow.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertEqual(app.switches["modules.enabled.\(scopedID)"].value as? String, "1")

        // Verify Module Permissions & Impact lists global modules before profile-scoped modules.
        let impactEntry = app.buttons["modules.impact"]
        app.scrollTo(impactEntry)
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
        app.selectTab(dashboardTab)
        let diagnosticsButton = app.buttons["dashboard.diagnostics"]
        XCTAssertTrue(diagnosticsButton.waitForExistence(timeout: 5))
        diagnosticsButton.tap()
        let rulesButton = app.buttons["diagnostics.rules"]
        XCTAssertTrue(rulesButton.waitForExistence(timeout: 5))
        rulesButton.tap()
        let destination = app.textFields["ruleTest.destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.replaceText("\(scopedHost)\n")
        XCTAssertTrue(app.staticTexts[scopedRule].waitForExistence(timeout: 10))
        let scopedSource = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", scopedModuleName)
        ).firstMatch
        XCTAssertTrue(scopedSource.waitForExistence(timeout: 5))
        // RuleTestView scrolls down to ruleTest.result; scroll back to the input field before re-testing.
        app.scrollTo(destination, towardTop: true)
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.replaceText("\(globalHost)\n")
        XCTAssertTrue(app.staticTexts[globalRule].waitForExistence(timeout: 10))
        let globalSource = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", globalModuleName)
        ).firstMatch
        XCTAssertTrue(globalSource.waitForExistence(timeout: 5))

        // Relaunch and verify both global and profile-scoped modules persisted enabled.
        app.terminate()
        app.launch()
        app.selectTab(profilesTab)

        XCTAssertTrue(modulesShortcut.waitForExistence(timeout: 5))
        modulesShortcut.tap()
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(scopedID)"].value as? String, "1")
        app.navigationBars["Surge Modules"].dismissUsingButton("Done")

        XCTAssertTrue(app.buttons["profiles.modules"].waitForExistence(timeout: 5))
        app.buttons["profiles.modules"].tap()
        XCTAssertTrue(globalRow.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(globalID)"].value as? String, "1")
        app.scrollTo(scopedRow)
        XCTAssertTrue(scopedRow.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(scopedID)"].value as? String, "1")
    }
}
