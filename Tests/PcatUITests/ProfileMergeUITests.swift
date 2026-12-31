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
        let app = launchEnglish()
        let profilesTab = app.tabBars.buttons["Profiles"]
        app.selectTab(profilesTab)

        let prefix = "MergeUI " + UUID().uuidString.prefix(8)
        let nameA = "\(prefix)A"
        let nameB = "\(prefix)B"
        let nameMerged = "\(prefix)M"

        // Registered before anything is created so a failing run still
        // cleans up; profiles that never came into existence are skipped.
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard profilesTab.waitForExistence(timeout: 15) else { return }
            profilesTab.tap()
            for name in [nameA, nameB, nameMerged] {
                app.deleteProfile(named: name)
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
        app.createProfile(named: nameA, yaml: yamlA)
        app.createProfile(named: nameB, yaml: yamlB)

        // Selection mode replaces tap-to-activate; Merge stays disabled
        // until two profiles are checked.
        let select = app.buttons["profiles.select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        select.tap()

        let merge = app.buttons["profiles.merge"]
        XCTAssertTrue(merge.waitForExistence(timeout: 5))
        XCTAssertFalse(merge.isEnabled, "Merge must stay disabled without two selections")

        let rowA = app.profileRow(named: nameA)
        XCTAssertTrue(rowA.waitForExistence(timeout: 5))
        rowA.tap()
        let rowB = app.profileRow(named: nameB)
        XCTAssertTrue(rowB.waitForExistence(timeout: 5))
        rowB.tap()
        XCTAssertTrue(merge.isEnabled, "Merge must enable once two profiles are selected")

        merge.tap()
        app.textFields["profile.merge.name"].enterFixtureText(nameMerged)
        app.navigationBars["Merge Profiles"].dismissUsingButton("Save")

        let mergedRow = app.profileRow(named: nameMerged)
        XCTAssertTrue(merge.waitForNonExistence(timeout: 5), "Saving a merge should leave selection mode")
        // Existing profiles can push the newly appended row below the visible list.
        app.scrollTo(mergedRow, requireHittable: true)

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
}
