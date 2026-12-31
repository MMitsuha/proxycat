import XCTest

@MainActor
final class MitmProfileConfigUITests: XCTestCase {
    func testProfileScopedModulesReorderReviewAndPersist() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()

        let suffix = String(UUID().uuidString.prefix(8))
        let profileName = "Scope UI " + suffix
        let firstModule = "First Scope " + suffix
        let secondModule = "Second Scope " + suffix

        let yaml = """
        mode: rule
        proxies:
        - name: NodeA
          type: ss
          server: node-a.example
          port: 8388
          cipher: aes-256-gcm
          password: secret
        proxy-groups:
        - name: CustomProxy
          type: select
          proxies: [NodeA, DIRECT]
        rules:
        - MATCH,DIRECT
        """
        let profileRow = createProfile(named: profileName, yaml: yaml, in: app)

        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard profiles.waitForExistence(timeout: 15) else { return }
            profiles.tap()
            let modulesLink = app.buttons["profiles.modules"]
            if modulesLink.waitForExistence(timeout: 5) {
                modulesLink.tap()
                for moduleName in [firstModule, secondModule] {
                    let target = app.buttons.matching(
                        NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", moduleName)
                    ).firstMatch
                    if target.waitForExistence(timeout: 3) {
                        app.deleteTestModule(target, named: moduleName)
                    }
                }
                app.navigationBars.buttons.firstMatch.tap()
            }
            let targetProfile = app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", profileName)
            ).firstMatch
            app.scrollModuleView(to: targetProfile)
            if targetProfile.waitForExistence(timeout: 5) {
                targetProfile.swipeLeft()
                let delete = app.buttons["Delete"]
                if delete.waitForExistence(timeout: 3) {
                    delete.tap()
                    _ = targetProfile.waitForNonExistence(timeout: 5)
                }
            }
        }

        // Open profile-scoped Surge Modules via the profile menu.
        openProfileModules(for: profileRow, named: profileName, in: app)

        let firstRule = "DOMAIN,shared-\(suffix).example.test,CustomProxy"
        let secondRule = "DOMAIN,shared-\(suffix).example.test,REJECT"

        let rowFirst = addEnabledRuleModule(
            named: firstModule,
            source: "[Rule]\n\(firstRule)",
            expectingInReview: [profileName, firstRule],
            in: app
        )
        let rowSecond = addEnabledRuleModule(
            named: secondModule,
            source: "[Rule]\n\(secondRule)",
            expectingInReview: [profileName, firstRule, secondRule],
            in: app
        )

        let firstID = rowFirst.identifier.replacingOccurrences(of: "modules.row.", with: "")
        let secondID = rowSecond.identifier.replacingOccurrences(of: "modules.row.", with: "")
        XCTAssertLessThan(rowFirst.frame.minY, rowSecond.frame.minY)

        // Capture screenshot attachment of the profile-scoped Surge Modules screen.
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Profile Surge Modules"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        // Reorder enabled modules using the row menu and confirm combined review order.
        let secondMenu = app.buttons["modules.menu.\(secondID)"]
        XCTAssertTrue(secondMenu.waitForExistence(timeout: 5))
        secondMenu.tap()
        let moveUp = app.buttons["Move Up"]
        XCTAssertTrue(moveUp.waitForExistence(timeout: 5))
        moveUp.tap()
        app.approveModuleReviewSheet(expecting: [profileName, secondRule, firstRule], dismissesEditor: false)

        let reordered = expectation(
            for: NSPredicate { _, _ in
                rowSecond.exists && rowFirst.exists && rowSecond.frame.minY < rowFirst.frame.minY
            },
            evaluatedWith: nil
        )
        wait(for: [reordered], timeout: 5)

        // Module Permissions & Impact must display the updated execution order.
        let impact = app.buttons["modules.impact"]
        app.scrollModuleView(to: impact)
        impact.tap()
        XCTAssertTrue(app.navigationBars["Module Permissions & Impact"].waitForExistence(timeout: 5))
        let secondImpactLabel = app.waitForHittableMatch(
            in: app.staticTexts.matching(NSPredicate(format: "label == %@", secondModule)),
            timeout: 8,
            scroll: false,
            description: "second module in execution order"
        )
        let firstImpactLabel = app.waitForHittableMatch(
            in: app.staticTexts.matching(NSPredicate(format: "label == %@", firstModule)),
            timeout: 8,
            scroll: false,
            description: "first module in execution order"
        )
        XCTAssertLessThan(secondImpactLabel.frame.minY, firstImpactLabel.frame.minY)
        app.navigationBars["Module Permissions & Impact"].buttons.firstMatch.tap()

        // Changing a module's target profile in the editor must reset its routing grant.
        rowSecond.tap()
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        let allowPolicy = app.switches["module.allowPolicy"]
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        XCTAssertEqual(allowPolicy.value as? String, "1")
        let nameField = app.textFields["module.name"]
        app.scrollModuleView(to: nameField, towardTop: true)
        let profilePicker = app.waitForHittableMatch(
            in: app.buttons.matching(
                NSPredicate(
                    format: "label CONTAINS %@ AND NOT (identifier BEGINSWITH 'profile.')",
                    profileName
                )
            ),
            timeout: 5,
            scroll: false,
            description: "Profile picker for \(profileName)"
        )
        profilePicker.tap()
        let allProfiles = app.buttons["All Profiles"]
        XCTAssertTrue(allProfiles.waitForExistence(timeout: 5))
        allProfiles.tap()
        app.scrollModuleView(to: allowPolicy)
        let revoked = expectation(for: NSPredicate(format: "value == %@", "0"), evaluatedWith: allowPolicy)
        wait(for: [revoked], timeout: 5)
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")

        // A Surge rule targeting a policy missing from this profile must fail in review.
        app.chooseModuleAction("New / Paste Module")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))
        app.textViews["module.source"].enterFixtureText("[Rule]\nDOMAIN,unknown-\(suffix).example.test,MissingGroup")
        let validate = app.buttons["module.validate"]
        app.scrollModuleView(to: validate)
        validate.tap()
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        app.setModuleSwitch(allowPolicy, to: "1")
        let editorEnabled = app.switches["module.enabled"]
        app.scrollModuleView(to: editorEnabled, towardTop: true)
        app.setModuleSwitch(editorEnabled, to: "1")
        app.buttons["module.save"].tap()
        XCTAssertTrue(app.navigationBars["Review Effective Rules"].waitForExistence(timeout: 10))
        let missingPolicy = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Unknown Surge policy: MissingGroup")
        ).firstMatch
        XCTAssertTrue(missingPolicy.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["module.apply"].isEnabled)
        app.navigationBars["Review Effective Rules"].dismissUsingButton("Cancel")
        app.navigationBars["Surge Module"].dismissUsingButton("Cancel")

        app.navigationBars["Surge Modules"].dismissUsingButton("Done")

        // Relaunch and confirm profile-scoped order and enabled states persisted.
        app.terminate()
        app.launch()
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        openProfileModules(for: profileRow, named: profileName, in: app)
        XCTAssertTrue(rowFirst.waitForExistence(timeout: 8))
        XCTAssertTrue(rowSecond.waitForExistence(timeout: 8))
        XCTAssertLessThan(rowSecond.frame.minY, rowFirst.frame.minY)
        let firstToggle = app.switches["modules.enabled.\(firstID)"]
        let secondToggle = app.switches["modules.enabled.\(secondID)"]
        XCTAssertEqual(firstToggle.value as? String, "1")
        XCTAssertEqual(secondToggle.value as? String, "1")

        // Disabling one enabled module while another stays enabled must require review.
        app.tapModuleSwitch(secondToggle)
        app.approveModuleReviewSheet(expecting: [profileName, firstRule], dismissesEditor: false)
        let secondDisabled = expectation(
            for: NSPredicate(format: "value == %@", "0"),
            evaluatedWith: secondToggle
        )
        wait(for: [secondDisabled], timeout: 8)
        XCTAssertEqual(firstToggle.value as? String, "1")
        app.navigationBars["Surge Modules"].dismissUsingButton("Done")
    }

    func testProfileEditorRejectsLegacyReservedYAMLKeys() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()

        let name = "Legacy YAML " + UUID().uuidString.prefix(8)
        app.navigationBars.buttons["Add"].tap()
        app.buttons["New / Paste YAML"].tap()
        XCTAssertTrue(app.navigationBars["New Profile"].waitForExistence(timeout: 5))

        let nameField = app.textFields["profileEditor.name"]
        nameField.enterFixtureText(name)
        let yamlEditor = app.textViews["profileEditor.yaml"]
        let saveButton = app.navigationBars["New Profile"].buttons["Save"]

        let rejectedYAMLs: [(yaml: String, expectedError: String)] = [
            (
                """
                mode: rule
                mitm:
                  enable: false
                  ports: [443]
                rules:
                - MATCH,DIRECT
                """,
                "unknown field"
            ),
            (
                """
                mode: rule
                mitm:
                rules:
                - MATCH,DIRECT
                """,
                "Import HTTPS rules separately as Surge modules"
            ),
            (
                """
                mode: rule
                module: []
                rules:
                - MATCH,DIRECT
                """,
                "Import HTTPS rules separately as Surge modules"
            ),
            (
                """
                mode: rule
                script: []
                rules:
                - MATCH,DIRECT
                """,
                "Import HTTPS rules separately as Surge modules"
            ),
        ]

        for testCase in rejectedYAMLs {
            yamlEditor.enterFixtureText(testCase.yaml)
            let readyToSave = expectation(
                for: NSPredicate(format: "isEnabled == YES"),
                evaluatedWith: saveButton
            )
            wait(for: [readyToSave], timeout: 5)
            saveButton.tap()
            app.dismissAlert(titled: "Save failed", containing: testCase.expectedError)
            XCTAssertFalse(saveButton.isEnabled)
        }

        app.navigationBars["New Profile"].dismissUsingButton("Cancel")
        let created = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        XCTAssertFalse(created.exists)
    }

    private func createProfile(named name: String, yaml: String, in app: XCUIApplication) -> XCUIElement {
        app.saveNewProfile(named: name, yaml: yaml)
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        app.scrollModuleView(to: row)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        return row
    }

    private func openProfileModules(for row: XCUIElement, named profileName: String, in app: XCUIApplication) {
        app.scrollModuleView(to: row)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 1)
        let action = app.buttons["Surge Modules"]
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.tap()
        XCTAssertTrue(app.navigationBars["Surge Modules"].waitForExistence(timeout: 10))
        let header = app.staticTexts.matching(
            NSPredicate(format: "label ==[c] %@", profileName)
        ).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 5))
    }

    private func addEnabledRuleModule(
        named name: String,
        source: String,
        expectingInReview: [String],
        in app: XCUIApplication
    ) -> XCUIElement {
        app.chooseModuleAction("New / Paste Module")
        XCTAssertTrue(app.navigationBars["Surge Module"].waitForExistence(timeout: 5))

        let nameField = app.textFields["module.name"]
        nameField.enterFixtureText(name)
        app.textViews["module.source"].enterFixtureText(source)

        let validate = app.buttons["module.validate"]
        app.scrollModuleView(to: validate)
        validate.tap()

        let allowPolicy = app.switches["module.allowPolicy"]
        app.scrollModuleView(to: allowPolicy)
        XCTAssertTrue(allowPolicy.waitForExistence(timeout: 10))
        app.setModuleSwitch(allowPolicy, to: "1")

        let enabled = app.switches["module.enabled"]
        app.scrollModuleView(to: enabled, towardTop: true)
        app.setModuleSwitch(enabled, to: "1")

        app.buttons["module.save"].tap()
        app.approveModuleReviewSheet(expecting: expectingInReview)

        let row = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        return row
    }
}
