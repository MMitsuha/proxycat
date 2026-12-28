import XCTest

@MainActor
extension XCUIElement {
    /// Verify replacement before saving. A missed Select All can leave the
    /// default name in place even though the row contains the test suffix.
    func enterFixtureText(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitForExistence(timeout: 5), file: file, line: line)
        for _ in 0..<2 {
            if elementType == .textField {
                // Selection gestures can leave the insertion point inside the default value.
                // Clear from the trailing edge, including any partial input from the first try.
                coordinate(withNormalizedOffset: CGVector(dx: 0.999, dy: 0.5)).tap()
                let count = (value as? String)?.count ?? 0
                typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count) + text)
            } else {
                tap()
                typeKey("a", modifierFlags: .command)
                typeText(text)
            }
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
