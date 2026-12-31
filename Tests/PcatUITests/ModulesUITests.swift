import XCTest

@MainActor
extension XCUIApplication {
    func chooseModuleAction(_ title: String) {
        let add = buttons["modules.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        // An empty list already contains these actions. Opening the menu
        // then exposes two buttons with the same label to XCUITest.
        let action = buttons[title]
        if !action.exists { add.tap() }
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
    }

    func deleteTestModule(_ row: XCUIElement, named name: String) {
        let alert = alerts["Delete Module?"]
        let delete = buttons["Delete"]
        scrollModuleView(to: row)
        row.swipeLeft()
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        // A tap during the swipe animation can close the row without opening the alert.
        if !alert.waitForExistence(timeout: 3), !alerts.firstMatch.exists, !delete.exists {
            row.swipeLeft()
            XCTAssertTrue(delete.waitForExistence(timeout: 5))
            delete.tap()
        }
        guard alert.staticTexts[name].waitForExistence(timeout: 5) else {
            return XCTFail("Could not confirm deletion of the test module \(name)")
        }
        alert.dismissUsingButton("Delete")
        if row.waitForNonExistence(timeout: 3) { return }
        // Deleting an enabled module while another enabled module remains requires review.
        let reviewBar = navigationBars["Review Effective Rules"]
        if reviewBar.waitForExistence(timeout: 5) {
            approveModuleReviewSheet(dismissesEditor: false)
        }
        XCTAssertTrue(row.waitForNonExistence(timeout: 8))
    }

    func tapModuleSwitch(_ toggle: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        scrollModuleView(to: toggle)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), file: file, line: line)
        let control = toggle.switches.firstMatch
        if control.exists {
            control.tap()
        } else if toggle.frame.width <= 80 {
            toggle.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
    }

    func setModuleSwitch(
        _ toggle: XCUIElement,
        to value: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        scrollModuleView(to: toggle)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), file: file, line: line)
        for _ in 0..<2 {
            if toggle.value as? String == value { return }
            tapModuleSwitch(toggle, file: file, line: line)
            let updated = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value),
                object: toggle
            )
            if XCTWaiter.wait(for: [updated], timeout: 5) == .completed { return }
        }
        XCTAssertEqual(toggle.value as? String, value, file: file, line: line)
    }

    func approveModuleReviewSheet(
        expecting expectedTexts: [String] = [],
        dismissesEditor: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let reviewBar = navigationBars["Review Effective Rules"]
        XCTAssertTrue(reviewBar.waitForExistence(timeout: 10), "Review sheet did not appear", file: file, line: line)
        let apply = buttons["module.apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5), file: file, line: line)
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == YES"),
            object: apply
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [ready], timeout: 10),
            .completed,
            "Apply button did not become enabled in review sheet",
            file: file,
            line: line
        )
        for text in expectedTexts {
            let query = staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text))
            waitForHittableMatch(in: query, timeout: 8, description: "review text '\(text)'", file: file, line: line)
        }
        apply.tap()
        XCTAssertTrue(reviewBar.waitForNonExistence(timeout: 10), "Review sheet did not dismiss", file: file, line: line)
        if dismissesEditor {
            XCTAssertTrue(
                navigationBars["Surge Module"].waitForNonExistence(timeout: 10),
                "Module editor did not dismiss after applying review",
                file: file,
                line: line
            )
        }
    }

    func dismissAlert(
        titled title: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let alert = alerts[title]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "Expected alert '\(title)'", file: file, line: line)
        let message = alert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", substring)
        ).firstMatch
        XCTAssertTrue(
            message.waitForExistence(timeout: 5),
            "Expected alert '\(title)' to contain '\(substring)'",
            file: file,
            line: line
        )
        alert.dismissUsingButton("OK")
    }

    /// Finds a visible, hittable element matching `query`, scrolling if needed.
    /// Avoids `hittable` in `NSPredicate` (which XCUITest rejects with
    /// `XCTElementQueryInvalidPredicate`) while skipping obscured elements
    /// behind modal sheets.
    @discardableResult
    func waitForHittableMatch(
        in query: XCUIElementQuery,
        timeout: TimeInterval = 8,
        scroll: Bool = true,
        towardTop: Bool = false,
        description: String = "matching element",
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        var drags = 0
        var waitedBeforeScroll = false
        while true {
            if let hit = query.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) {
                return hit
            }
            if Date() >= deadline { break }
            if !waitedBeforeScroll {
                waitedBeforeScroll = true
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                continue
            }
            if scroll && drags < 8 {
                let window = windows.firstMatch
                if window.exists {
                    let hasKeyboard = keyboards.firstMatch.exists
                    let startY: CGFloat = towardTop ? (hasKeyboard ? 0.22 : 0.30) : (hasKeyboard ? 0.48 : 0.72)
                    let endY: CGFloat = towardTop ? (hasKeyboard ? 0.48 : 0.74) : (hasKeyboard ? 0.20 : 0.28)
                    let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
                    let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
                    from.press(forDuration: 0.12, thenDragTo: to)
                    drags += 1
                    continue
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("Timed out waiting for hittable \(description)", file: file, line: line)
        return query.firstMatch
    }

    func scrollModuleView(to element: XCUIElement, towardTop: Bool = false) {
        let window = windows.firstMatch
        for _ in 0..<10 {
            if element.exists && element.isHittable { return }
            if element.waitForExistence(timeout: 0.5), element.isHittable { return }
            guard window.exists else { break }
            let hasKeyboard = keyboards.firstMatch.exists
            let startY: CGFloat = towardTop ? (hasKeyboard ? 0.22 : 0.30) : (hasKeyboard ? 0.48 : 0.72)
            let endY: CGFloat = towardTop ? (hasKeyboard ? 0.48 : 0.74) : (hasKeyboard ? 0.20 : 0.28)
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
            from.press(forDuration: 0.12, thenDragTo: to)
        }
    }
}

@MainActor
extension XCUIElement {
    func dismissUsingButton(_ title: String) {
        // The underlying list can already be in the accessibility tree
        // while the alert or editor is still intercepting taps.
        let button = buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        if waitForNonExistence(timeout: 3) { return }
        if button.isHittable { button.tap() }
        XCTAssertTrue(waitForNonExistence(timeout: 5))
    }
}

@MainActor
final class ModulesUITests: XCTestCase {
    private func launchModules() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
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
            let target = self.moduleRow(named: name, in: app)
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
        app.scrollModuleView(to: validate)
        validate.tap()

        let allowPolicy = app.switches["module.allowPolicy"]
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        XCTAssertEqual(allowPolicy.value as? String, "0")
        XCTAssertFalse(app.switches["module.allowHTTPS"].exists, "Rule-only module must not request HTTPS permission")
        let initialRule = app.staticTexts["DOMAIN,old.example.test,DIRECT"]
        app.scrollModuleView(to: initialRule)
        XCTAssertTrue(initialRule.waitForExistence(timeout: 5))

        app.scrollModuleView(to: nameField, towardTop: true)
        XCTAssertEqual(nameField.value as? String, "RuleAuto")
        nameField.enterFixtureText(name)
        dismissKeyboardIfPresent(via: nameField, in: app)

        // Multi-line #!arguments must expose every declared parameter.
        let hostParam = app.textFields["module.parameter.host"]
        let policyParam = app.textFields["module.parameter.policy"]
        app.scrollModuleView(to: hostParam)
        XCTAssertEqual(hostParam.value as? String, "old.example.test")
        hostParam.enterFixtureText(updatedHost)
        app.scrollModuleView(to: policyParam)
        XCTAssertEqual(policyParam.value as? String, "DIRECT")
        policyParam.enterFixtureText("REJECT")
        dismissKeyboardIfPresent(via: policyParam, in: app)

        let expandedRule = "DOMAIN,\(updatedHost),REJECT"
        let previewRule = app.staticTexts[expandedRule]
        app.scrollModuleView(to: previewRule)
        XCTAssertTrue(previewRule.waitForExistence(timeout: 10))

        // Save disabled first: no review sheet required.
        let save = app.buttons["module.save"]
        save.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForNonExistence(timeout: 10))

        let row = moduleRow(named: name, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        let id = row.identifier.replacingOccurrences(of: "modules.row.", with: "")
        let rowToggle = app.switches["modules.enabled.\(id)"]
        XCTAssertEqual(rowToggle.value as? String, "0")

        // Turning a disabled module ON opens the editor pre-enabled and requires explicit consent.
        app.tapModuleSwitch(rowToggle)
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        let editorEnabled = app.switches["module.enabled"]
        XCTAssertTrue(editorEnabled.waitForExistence(timeout: 5))
        XCTAssertEqual(editorEnabled.value as? String, "1")

        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Approve routing rules before enabling this module.")

        app.setModuleSwitch(allowPolicy, to: "1")
        save.tap()
        app.approveModuleReviewSheet(expecting: ["All Profiles", expandedRule])

        XCTAssertTrue(rowToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(rowToggle.value as? String, "1")

        // Inspect Module Permissions & Impact.
        let impact = app.buttons["modules.impact"]
        app.scrollModuleView(to: impact)
        impact.tap()
        XCTAssertTrue(app.navigationBars["Module Permissions & Impact"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", "Execution Order")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts[name].waitForExistence(timeout: 5))
        let impactRule = app.staticTexts[expandedRule]
        app.scrollModuleView(to: impactRule)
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
        app.scrollModuleView(to: hostParam)
        XCTAssertTrue(hostParam.waitForExistence(timeout: 10))
        XCTAssertEqual(hostParam.value as? String, updatedHost)
        app.scrollModuleView(to: policyParam)
        XCTAssertTrue(policyParam.waitForExistence(timeout: 5))
        XCTAssertEqual(policyParam.value as? String, "REJECT")
        app.scrollModuleView(to: allowPolicy)
        XCTAssertEqual(allowPolicy.value as? String, "1")

        // Editing a parameter must revoke the existing routing grant until re-approved.
        app.scrollModuleView(to: hostParam, towardTop: true)
        hostParam.enterFixtureText(revokedHost)
        dismissKeyboardIfPresent(via: hostParam, in: app)
        let revokedRule = "DOMAIN,\(revokedHost),REJECT"
        let revokedRuleLabel = app.staticTexts[revokedRule]
        app.scrollModuleView(to: revokedRuleLabel)
        XCTAssertTrue(revokedRuleLabel.waitForExistence(timeout: 10))
        app.scrollModuleView(to: allowPolicy, towardTop: true)
        XCTAssertEqual(allowPolicy.value as? String, "0")

        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Approve routing rules before enabling this module.")
        app.setModuleSwitch(allowPolicy, to: "1")
        save.tap()
        app.approveModuleReviewSheet(expecting: [revokedRule])

        // Editing source must also revoke the grant before saving.
        row.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        let sourceEditor = app.textViews["module.source"]
        app.scrollModuleView(to: sourceEditor, towardTop: true)
        sourceEditor.enterFixtureText("[Rule]\nDOMAIN,\(editedSourceHost),DIRECT")
        app.scrollModuleView(to: validate)
        validate.tap()
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        XCTAssertEqual(allowPolicy.value as? String, "0")
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")

        // Pausing the module disables it and clears grants.
        app.tapModuleSwitch(rowToggle)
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
        app.scrollModuleView(to: allowPolicy)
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
            let target = self.moduleRow(named: name, in: app)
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
        dismissKeyboardIfPresent(via: nameField, in: app)

        let editorEnabled = app.switches["module.enabled"]
        XCTAssertEqual(editorEnabled.value as? String, "0")

        let siteParam = app.textFields["module.parameter.site"]
        app.scrollModuleView(to: siteParam)
        XCTAssertTrue(siteParam.waitForExistence(timeout: 5))
        XCTAssertEqual(siteParam.value as? String, "api.example.test")
        siteParam.enterFixtureText(customHost)
        dismissKeyboardIfPresent(via: siteParam, in: app)

        let hostPreview = app.staticTexts[customHost]
        app.scrollModuleView(to: hostPreview)
        XCTAssertTrue(hostPreview.waitForExistence(timeout: 10))
        let allowHTTPS = app.switches["module.allowHTTPS"]
        app.scrollModuleView(to: allowHTTPS, towardTop: true)
        XCTAssertTrue(allowHTTPS.waitForExistence(timeout: 5))
        XCTAssertEqual(allowHTTPS.value as? String, "0")
        XCTAssertFalse(app.switches["module.allowPolicy"].exists)

        // Enabling HTTPS without explicit consent must fail.
        app.scrollModuleView(to: editorEnabled, towardTop: true)
        app.setModuleSwitch(editorEnabled, to: "1")
        let save = app.buttons["module.save"]
        save.tap()
        app.dismissAlert(titled: "Action failed", containing: "Approve HTTPS rewriting before enabling this module.")

        // Granting HTTPS consent without a trusted CA must fail without installing a CA.
        app.setModuleSwitch(allowHTTPS, to: "1")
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
        app.scrollModuleView(to: editorEnabled, towardTop: true)
        app.setModuleSwitch(editorEnabled, to: "0")
        save.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForNonExistence(timeout: 10))

        let row = moduleRow(named: name, in: app)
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
        app.scrollModuleView(to: siteParam)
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
            app.scrollModuleView(to: sourceEditor, towardTop: true)
            sourceEditor.enterFixtureText(testCase.source)
            app.scrollModuleView(to: validate)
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

    private func moduleRow(named name: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", name)
        ).firstMatch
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

    private func dismissKeyboardIfPresent(via field: XCUIElement, in app: XCUIApplication) {
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            field.typeText("\n")
            _ = keyboard.waitForNonExistence(timeout: 3)
        }
    }
}
