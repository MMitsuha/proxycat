import XCTest

@MainActor
final class MainWindowUITests: XCTestCase {
    func testLaunchOpensMainWindow() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
    }
}
