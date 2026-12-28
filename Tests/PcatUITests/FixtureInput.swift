import XCTest

@MainActor
extension XCUIElement {
    /// Verify replacement before saving. A missed Select All can leave the
    /// default name in place even though the row contains the test suffix.
    func enterFixtureText(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitForExistence(timeout: 5), file: file, line: line)
        for attempt in 0..<2 {
            if elementType == .textField && attempt == 0 {
                // A triple tap selects the entire single-line name even when
                // the simulator drops the Command modifier during focus changes.
                tap(withNumberOfTaps: 3, numberOfTouches: 1)
            } else {
                tap()
                typeKey("a", modifierFlags: .command)
            }
            typeText(text)
            if value as? String == text { return }
        }
        XCTAssertEqual(value as? String, text, file: file, line: line)
    }
}

@MainActor
extension XCUIApplication {
    func saveNewProfile(named name: String, yaml: String) {
        navigationBars.buttons["Add"].tap()
        buttons["New / Paste YAML"].tap()
        textFields["profileEditor.name"].enterFixtureText(name)
        textViews["profileEditor.yaml"].enterFixtureText(yaml)
        navigationBars["New Profile"].dismissUsingButton("Save")
    }
}
