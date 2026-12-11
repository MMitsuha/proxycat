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
        let palette = app.otherElements["UIColorPicker"]
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        palette.segmentedControls.buttons.firstMatch.tap()
        // The grid labels use the system language and end with the shade's lightness.
        palette.otherElements.matching(NSPredicate(format: "label ENDSWITH ' 67'")).firstMatch.tap()
        palette.staticTexts["Theme Color"].swipeDown()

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
