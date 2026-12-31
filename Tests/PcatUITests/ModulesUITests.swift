import XCTest

@MainActor
final class ModulesUITests: XCTestCase {
    private func launchModules() -> XCUIApplication {
        let app = launchEnglish()
        openModules(in: app)
        return app
    }

    func testRuleModuleAutoNameParametersGrantsReviewAndPersistenceE2E() {
        let app = launchModules()
        let suffix = String(UUID().uuidString.prefix(8))
        let name = "Rule UI " + suffix
        let updatedHost = "rule-\(suffix).example.test"
        let revokedHost = "revoked-\(suffix).example.test"
        let editedSourceHost = "edited-\(suffix).example.test"

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            self.openModules(in: app)
            let target = app.moduleRow(named: name)
            if target.waitForExistence(timeout: 5) {
                app.deleteTestModule(target, named: name)
            }
        }

        app.chooseModuleAction("New / Paste Module")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))

        // Leave name blank so first validation auto-fills it from #!name.
        let nameField = app.textFields["module.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        let source = """
        #!name=RuleAuto
        #!desc=Demo routing filter
        #!arguments=host:old.example.test
        #!arguments=policy:DIRECT
        [Rule]
        DOMAIN,{{{host}}},{{{policy}}}
        """
        app.textViews["module.source"].enterFixtureText(source)
        let validate = app.buttons["module.validate"]
        app.scrollTo(validate)
        validate.tap()

        let allowPolicy = app.switches["module.allowPolicy"]
        app.scrollTo(allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        XCTAssertEqual(allowPolicy.value as? String, "0")
        XCTAssertFalse(app.switches["module.allowHTTPS"].exists, "Rule-only module must not request HTTPS permission")
        let initialRule = app.staticTexts["DOMAIN,old.example.test,DIRECT"]
        app.scrollTo(initialRule)
        XCTAssertTrue(initialRule.waitForExistence(timeout: 5))

        app.scrollTo(nameField, towardTop: true)
        XCTAssertEqual(nameField.value as? String, "RuleAuto")
        nameField.enterFixtureText(name)
        app.dismissKeyboardIfPresent(via: nameField)

        // Multi-line #!arguments must expose every declared parameter.
        let hostParam = app.textFields["module.parameter.host"]
        let policyParam = app.textFields["module.parameter.policy"]
        app.scrollTo(hostParam)
        XCTAssertEqual(hostParam.value as? String, "old.example.test")
        hostParam.enterFixtureText(updatedHost)
        app.scrollTo(policyParam)
        XCTAssertEqual(policyParam.value as? String, "DIRECT")
        policyParam.enterFixtureText("REJECT")
        app.dismissKeyboardIfPresent(via: policyParam)

        let expandedRule = "DOMAIN,\(updatedHost),REJECT"
        let previewRule = app.staticTexts[expandedRule]
        app.scrollTo(previewRule)
        XCTAssertTrue(previewRule.waitForExistence(timeout: 10))

        // Save disabled first: no review sheet required.
        let save = app.buttons["module.save"]
        save.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForNonExistence(timeout: 10))

        let row = app.moduleRow(named: name)
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        let id = row.identifier.replacingOccurrences(of: "modules.row.", with: "")
        let rowToggle = app.switches["modules.enabled.\(id)"]
        XCTAssertEqual(rowToggle.value as? String, "0")

        // Turning a disabled module ON opens the editor pre-enabled and requires explicit consent.
        app.tapSwitch(rowToggle)
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        let editorEnabled = app.switches["module.enabled"]
        XCTAssertTrue(editorEnabled.waitForExistence(timeout: 5))
        XCTAssertEqual(editorEnabled.value as? String, "1")

        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Approve routing rules before enabling this module.")

        app.setSwitch(allowPolicy, to: "1")
        save.tap()
        app.approveModuleReviewSheet(expecting: ["All Profiles", expandedRule])

        XCTAssertTrue(rowToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(rowToggle.value as? String, "1")

        // Inspect Module Permissions & Impact.
        let impact = app.buttons["modules.impact"]
        app.scrollTo(impact)
        impact.tap()
        XCTAssertTrue(app.navigationBars["Module Permissions & Impact"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Execution Order")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 5))
        let impactRule = app.staticTexts[expandedRule]
        app.scrollTo(impactRule)
        XCTAssertTrue(impactRule.waitForExistence(timeout: 5))
        app.navigationBars["Module Permissions & Impact"].buttons.firstMatch.tap()

        // Relaunch and confirm enabled state, parameters, and grant persisted.
        app.terminate()
        app.launch()
        openModules(in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertEqual(rowToggle.value as? String, "1")

        row.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        app.scrollTo(hostParam)
        XCTAssertTrue(hostParam.waitForExistence(timeout: 10))
        XCTAssertEqual(hostParam.value as? String, updatedHost)
        app.scrollTo(policyParam)
        XCTAssertTrue(policyParam.waitForExistence(timeout: 5))
        XCTAssertEqual(policyParam.value as? String, "REJECT")
        app.scrollTo(allowPolicy)
        XCTAssertEqual(allowPolicy.value as? String, "1")

        // Editing a parameter must revoke the existing routing grant until re-approved.
        app.scrollTo(hostParam, towardTop: true)
        hostParam.enterFixtureText(revokedHost)
        app.dismissKeyboardIfPresent(via: hostParam)
        let revokedRule = "DOMAIN,\(revokedHost),REJECT"
        let revokedRuleLabel = app.staticTexts[revokedRule]
        app.scrollTo(revokedRuleLabel)
        XCTAssertTrue(revokedRuleLabel.waitForExistence(timeout: 10))
        app.scrollTo(allowPolicy, towardTop: true)
        XCTAssertEqual(allowPolicy.value as? String, "0")

        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Approve routing rules before enabling this module.")
        app.setSwitch(allowPolicy, to: "1")
        save.tap()
        app.approveModuleReviewSheet(expecting: [revokedRule])

        // Editing source must also revoke the grant before saving.
        row.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        let sourceEditor = app.textViews["module.source"]
        app.scrollTo(sourceEditor, towardTop: true)
        sourceEditor.enterFixtureText("[Rule]\nDOMAIN,\(editedSourceHost),DIRECT")
        app.scrollTo(validate)
        validate.tap()
        app.scrollTo(allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        XCTAssertEqual(allowPolicy.value as? String, "0")
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")

        // Pausing the module disables it and clears grants.
        app.tapSwitch(rowToggle)
        if app.navigationBars["Review Effective Rules"].waitForExistence(timeout: 3) {
            app.approveModuleReviewSheet(dismissesEditor: false)
        }
        let disabled = expectation(
            for: NSPredicate(format: "value == %@", "0"),
            evaluatedWith: rowToggle
        )
        wait(for: [disabled], timeout: 8)
        row.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        app.scrollTo(allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        XCTAssertEqual(allowPolicy.value as? String, "0")
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")
    }

    func testHTTPSModuleRequiresConsentAndTrustedCAWithoutInstallingCA() {
        let app = launchModules()
        let suffix = String(UUID().uuidString.prefix(8))
        let name = "HTTPS UI " + suffix
        let customHost = "https-\(suffix).example.test"

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            self.openModules(in: app)
            let target = app.moduleRow(named: name)
            if target.waitForExistence(timeout: 5) {
                app.deleteTestModule(target, named: name)
            }
        }

        app.chooseModuleAction("Surge Example")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))

        let nameField = app.textFields["module.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        let exampleFilled = expectation(
            for: NSPredicate(format: "value == %@", "Example"),
            evaluatedWith: nameField
        )
        wait(for: [exampleFilled], timeout: 10)
        nameField.enterFixtureText(name)
        app.dismissKeyboardIfPresent(via: nameField)

        let editorEnabled = app.switches["module.enabled"]
        XCTAssertEqual(editorEnabled.value as? String, "0")

        let siteParam = app.textFields["module.parameter.site"]
        app.scrollTo(siteParam)
        XCTAssertTrue(siteParam.waitForExistence(timeout: 5))
        XCTAssertEqual(siteParam.value as? String, "api.example.test")
        siteParam.enterFixtureText(customHost)
        app.dismissKeyboardIfPresent(via: siteParam)

        let hostPreview = app.staticTexts[customHost]
        app.scrollTo(hostPreview)
        XCTAssertTrue(hostPreview.waitForExistence(timeout: 10))
        let allowHTTPS = app.switches["module.allowHTTPS"]
        app.scrollTo(allowHTTPS, towardTop: true)
        XCTAssertTrue(allowHTTPS.waitForExistence(timeout: 5))
        XCTAssertEqual(allowHTTPS.value as? String, "0")
        XCTAssertFalse(app.switches["module.allowPolicy"].exists)

        // Enabling HTTPS without explicit consent must fail.
        app.scrollTo(editorEnabled, towardTop: true)
        app.setSwitch(editorEnabled, to: "1")
        let save = app.buttons["module.save"]
        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Approve HTTPS rewriting before enabling this module.")

        // Granting HTTPS consent without a trusted CA must fail without installing a CA.
        app.setSwitch(allowHTTPS, to: "1")
        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Install and trust the local MITM certificate first.")

        // Inspect MITM Certificate screen read-only (never tap Install Certificate).
        let certQuery = app.buttons.matching(NSPredicate(format: "label == %@", "MITM Certificate"))
        let certLink = app.waitForHittableMatch(in: certQuery, timeout: 8, description: "MITM Certificate link")
        certLink.tap()
        XCTAssertTrue(app.navigationBars["MITM Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Install Certificate"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Refresh Status"].exists)
        XCTAssertFalse(app.staticTexts["Trusted"].exists)
        app.navigationBars["MITM Certificate"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))

        // Saving as a disabled draft still succeeds and persists across relaunch.
        app.scrollTo(editorEnabled, towardTop: true)
        app.setSwitch(editorEnabled, to: "0")
        save.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForNonExistence(timeout: 10))

        let row = app.moduleRow(named: name)
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        let id = row.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertEqual(app.switches["modules.enabled.\(id)"].value as? String, "0")

        app.terminate()
        app.launch()
        openModules(in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertEqual(app.switches["modules.enabled.\(id)"].value as? String, "0")
        row.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        app.scrollTo(siteParam)
        XCTAssertTrue(siteParam.waitForExistence(timeout: 10))
        XCTAssertEqual(siteParam.value as? String, customHost)
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")
    }

    func testRejectsUnsupportedSectionsPlatformMismatchLegacyFormatsAndInvalidURL() {
        let app = launchModules()
        app.chooseModuleAction("New / Paste Module")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))

        let sourceEditor = app.textViews["module.source"]
        let validate = app.buttons["module.validate"]
        let save = app.buttons["module.save"]

        let rejectedCases: [(label: String, source: String, expectedError: String)] = [
            (
                "Script section",
                """
                [Script]
                demo = type=http-request, pattern=^https://example\\.test, script-path=demo.js
                """,
                "script execution is unavailable"
            ),
            (
                "URL Rewrite section",
                """
                [URL Rewrite]
                ^https://example\\.test/old https://example.test/new 302
                """,
                "unsupported Surge section [URL Rewrite]"
            ),
            (
                "Body Rewrite section",
                """
                [Body Rewrite]
                http-response ^https://example\\.test old new
                """,
                "unsupported Surge section [Body Rewrite]"
            ),
            (
                "Panel section",
                """
                [Panel]
                Demo = title=Panel demo, content=Sample contents
                """,
                "unsupported Surge section [Panel]"
            ),
            (
                "Platform mismatch",
                """
                #!system=macOS
                [Rule]
                DOMAIN,mac-only.example.test,DIRECT
                """,
                "targets another platform"
            ),
            (
                "Legacy Stash format",
                """
                arguments:
                  shelf: default
                tiles:
                  - name: reading
                    title: Reading
                """,
                "expected section header"
            ),
            (
                "Legacy Quantumult X format",
                """
                hostname = reader.test
                (?<=view=)small(?=&) url 307 large
                """,
                "expected section header"
            ),
            (
                "Legacy Loon format",
                """
                [Rewrite]
                ^https://loon.example.test reject
                """,
                "unsupported Surge section [Rewrite]"
            ),
            (
                "Legacy MITM YAML format",
                """
                mitm:
                  enable: true
                  domains: [example.test]
                """,
                "expected section header"
            ),
            (
                "Empty Surge section",
                """
                [Rule]
                # empty
                """,
                "No active Surge rules"
            ),
            (
                "Invalid Header Rewrite regex",
                """
                [Header Rewrite]
                http-request [ header-add X-Test 1
                """,
                "invalid URL pattern"
            ),
        ]

        for testCase in rejectedCases {
            app.scrollTo(sourceEditor, towardTop: true)
            sourceEditor.enterFixtureText(testCase.source)
            app.scrollTo(validate)
            validate.tap()
            app.dismissAlert(titled: "Action failed", containing: testCase.expectedError)
        }

        // Saving an invalid source must also be rejected and keep the editor open.
        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "invalid URL pattern")
        XCTAssertTrue(app.navigationBars["Surge Module"].exists)
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")

        // Remote module download must reject non-HTTPS URLs before saving.
        app.chooseModuleAction("Download from URL")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        // TextField(..., axis: .vertical) is exposed as a textView on iOS.
        let urlField = app.descendants(matching: .any)["module.url"].firstMatch
        let download = app.buttons["module.download"]
        XCTAssertTrue(urlField.waitForExistence(timeout: 5))
        urlField.enterFixtureText("http://example.test/module.sgmodule")
        XCTAssertFalse(save.isEnabled)
        download.tap()
        app.dismissAlert(titled: "Action failed", containing: "HTTPS URL")
        XCTAssertFalse(save.isEnabled)
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")
    }

    private func openModules(in app: XCUIApplication) {
        app.selectTab(named: "Profiles")
        let modules = app.buttons["profiles.modules"]
        XCTAssertTrue(modules.waitForExistence(timeout: 5))
        modules.tap()
        XCTAssertTrue(app.buttons["modules.add"].waitForExistence(timeout: 5))
    }
}
