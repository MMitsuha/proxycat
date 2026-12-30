import XCTest

@MainActor
final class SettingsProfilesUITests: XCTestCase {
    private func open(_ tab: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let button = app.tabBars.buttons[tab]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        button.tap()
        return app
    }

    func testSearchFindsNestedSettings() {
        let app = open("Settings")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Theme Color")
        XCTAssertTrue(app.buttons["settings.profiles"].waitForNonExistence(timeout: 5))
        let appearance = app.buttons["settings.appearance"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        appearance.tap()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    }

    func testCurrentProfileShortcutsAndSelection() throws {
        let app = open("Profiles")
        let edit = app.buttons["profile.quick.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        for (action, title, dismiss) in [
            ("edit", "Edit Profile", "Cancel"),
            ("nodes", "Manage Nodes", "Done"),
            ("modules", "Surge Modules", "Done")
        ] {
            app.buttons["profile.quick." + action].tap()
            let warning = app.alerts["Edit Remote Profile?"]
            if warning.exists { warning.buttons["Continue Editing"].tap() }
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), title)
            app.navigationBars.buttons[dismiss].firstMatch.tap()
            XCTAssertTrue(edit.waitForExistence(timeout: 5))
        }
        if app.buttons["profiles.select"].exists {
            app.buttons["profiles.select"].tap()
            XCTAssertTrue(edit.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.buttons["profiles.merge"].isEnabled)
            app.navigationBars.buttons["Done"].tap()
            XCTAssertTrue(edit.waitForExistence(timeout: 5))
        }
    }
}
