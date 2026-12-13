import XCTest

final class ThemeColorUITests: XCTestCase {
    func testCustomThemeColorSurvivesRelaunchAndCanBeReset() throws {
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 15))
        settingsTab.tap()
        app.buttons["settings.appearance"].tap()

        let picker = app.buttons["settings.themeColor"]
        let reset = app.buttons["settings.resetThemeColor"]
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        if reset.isEnabled { reset.tap() }
        let defaultColor = try XCTUnwrap(picker.value as? String)

        // The accessibility frame covers the entire row. The trailing color well opens the picker.
        picker.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.5)).tap()
        // The system picker can expose its controls without a UIColorPicker container.
        let grid = app.segmentedControls.buttons.firstMatch
        guard grid.waitForExistence(timeout: 15) else {
            return XCTFail("Color grid unavailable after opening the picker: \(app.debugDescription)")
        }
        grid.tap()
        // The grid labels use the system language and end with the shade's lightness.
        app.otherElements.matching(NSPredicate(format: "label ENDSWITH ' 67'")).firstMatch.tap()
        grid.swipeDown()

        XCTAssertTrue(reset.isEnabled)
        let selectedColor = try XCTUnwrap(picker.value as? String)
        XCTAssertNotEqual(selectedColor, defaultColor)

        app.terminate()
        app.launch()
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 15))
        settingsTab.tap()
        app.buttons["settings.appearance"].tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.value as? String, selectedColor)

        reset.tap()
        XCTAssertFalse(reset.isEnabled)
        XCTAssertEqual(picker.value as? String, defaultColor)
    }
}
