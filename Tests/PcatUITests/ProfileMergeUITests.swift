import XCTest

/// Covers the profile list's multi-select merge flow: enter selection
/// mode, pick two local profiles, merge them into a new one, and verify
/// the combined YAML (both nodes plus the merged group membership) in the
/// editor. The editor is a plain text view without auto-indent, so the
/// fixtures type in verbatim; block sequences sit at their parent key's
/// indentation to keep the typed whitespace minimal.
@MainActor
final class ProfileMergeUITests: XCTestCase {
    func testMultiSelectMergesSelectedProfilesIntoANewProfile() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let profilesTab = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profilesTab.waitForExistence(timeout: 15))
        profilesTab.tap()

        let prefix = "MergeUI " + UUID().uuidString.prefix(8)
        let nameA = "\(prefix)A"
        let nameB = "\(prefix)B"
        let nameMerged = "\(prefix)M"

        // Registered before anything is created so a failing run still
        // cleans up; profiles that never came into existence are skipped.
        // The block stays self-contained — no instance-method calls — so
        // it captures only local values.
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            profilesTab.tap()
            for name in [nameA, nameB, nameMerged] {
                let target = app.descendants(matching: .any).matching(
                    NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
                ).firstMatch
                guard target.waitForExistence(timeout: 5) else { continue }
                target.swipeLeft()
                app.buttons["Delete"].tap()
                XCTAssertTrue(target.waitForNonExistence(timeout: 5))
            }
        }

        let yamlA = """
        proxies:
        - name: MergeA
          type: ss
          server: a.example
          port: 8388
          cipher: aes-256-gcm
          password: x
        proxy-groups:
        - name: Select
          type: select
          proxies: [MergeA, DIRECT]
        rules:
        - MATCH,Select
        """
        let yamlB = """
        proxies:
        - name: MergeB
          type: ss
          server: b.example
          port: 8389
          cipher: aes-256-gcm
          password: y
        proxy-groups:
        - name: Select
          type: select
          proxies: [MergeB, DIRECT]
        rules:
        - MATCH,Select
        """
        createProfile(named: nameA, yaml: yamlA, in: app)
        createProfile(named: nameB, yaml: yamlB, in: app)

        // Selection mode replaces tap-to-activate; Merge stays disabled
        // until two profiles are checked.
        let select = app.buttons["profiles.select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        select.tap()

        let merge = app.buttons["profiles.merge"]
        XCTAssertTrue(merge.waitForExistence(timeout: 5))
        XCTAssertFalse(merge.isEnabled, "Merge must stay disabled without two selections")

        let rowA = row(named: nameA, in: app)
        XCTAssertTrue(rowA.waitForExistence(timeout: 5))
        rowA.tap()
        let rowB = row(named: nameB, in: app)
        XCTAssertTrue(rowB.waitForExistence(timeout: 5))
        rowB.tap()
        XCTAssertTrue(merge.isEnabled, "Merge must enable once two profiles are selected")

        merge.tap()
        let nameField = app.textFields["profile.merge.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.tap()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeText(nameMerged)
        app.navigationBars.buttons["Save"].tap()

        let mergedRow = row(named: nameMerged, in: app)
        XCTAssertTrue(mergedRow.waitForExistence(timeout: 15))
        XCTAssertTrue(merge.waitForNonExistence(timeout: 5), "Saving a merge should leave selection mode")

        // The merged profile carries both nodes and the union of the
        // identically named groups' members.
        mergedRow.press(forDuration: 1)
        app.buttons["Edit"].tap()
        let editor = app.textViews["profileEditor.yaml"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let combined = expectation(
            for: NSPredicate(format: "value CONTAINS %@", "MergeA, DIRECT, MergeB"),
            evaluatedWith: editor
        )
        wait(for: [combined], timeout: 10)
        app.navigationBars.buttons["Cancel"].tap()
    }

    private func row(named name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
    }

    private func createProfile(named name: String, yaml: String, in app: XCUIApplication) {
        app.navigationBars.buttons["Add"].tap()
        app.buttons["New / Paste YAML"].tap()
        let nameField = app.textFields["profileEditor.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.tap()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeText(name)
        let editor = app.textViews["profileEditor.yaml"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        editor.tap()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeText(yaml)
        app.navigationBars.buttons["Save"].tap()
        XCTAssertTrue(row(named: name, in: app).waitForExistence(timeout: 15))
    }
}
