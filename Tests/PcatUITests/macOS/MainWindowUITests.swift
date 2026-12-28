import XCTest

@MainActor
final class MainWindowUITests: XCTestCase {
    func testLaunchOpensMainWindow() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
    }

    func testNetworkDiagnosticsOpensFromSidebar() {
        let app = launchInChinese()
        let main = app.windows["main"]
        main.staticTexts["tab.diagnostics"].click()
        XCTAssertTrue(main.buttons["diagnostics.run"].waitForExistence(timeout: 5))
        XCTAssertEqual(main.textFields["diagnostics.host"].value as? String, "www.apple.com")
    }

    func testToolbarSearchFiltersAndClearsAfterSidebarNavigation() {
        let app = launchInChinese()
        let main = app.windows["main"]
        main.staticTexts["tab.profiles"].click()
        let edit = main.buttons["profile.quick.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        let search = main.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.click()
        search.typeText("9174362590")
        XCTAssertTrue(edit.waitForNonExistence(timeout: 5))
        search.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        main.staticTexts["tab.logs"].click()
        XCTAssertTrue(main.buttons["logs.pause"].waitForExistence(timeout: 5))
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        main.staticTexts["tab.dashboard"].click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))
    }

    func testNewProfileUsesLocalizedDefaultName() {
        let app = launchInChinese()
        let main = app.windows["main"]
        main.staticTexts["tab.profiles"].click()
        main.menuButtons["profiles.add"].click()
        app.menuItems["新建或粘贴 YAML"].firstMatch.click()
        let name = main.textFields["profileEditor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "新建配置")
    }

    func testNodeEditorTabsFromServerToPort() {
        let app = launchInChinese()
        let main = app.windows["main"]
        main.staticTexts["tab.profiles"].click()
        let nodes = main.buttons["profile.quick.nodes"]
        XCTAssertTrue(nodes.waitForExistence(timeout: 5))
        nodes.click()
        main.buttons["添加节点"].firstMatch.click()
        let server = main.textFields["node.field.server"]
        XCTAssertTrue(server.waitForExistence(timeout: 5))
        server.click()
        server.typeText("127.0.0.1")
        server.typeKey(.tab, modifierFlags: [])
        app.typeText("443")
        XCTAssertEqual(server.value as? String, "127.0.0.1")
        XCTAssertEqual(main.textFields["node.field.port"].value as? String, "443")
        XCTAssertTrue(main.secureTextFields["node.field.password"].exists)
    }

    func testSettingsBackButtonIsOnLeadingSideAndReturnsToRoot() {
        let app = launchInChinese()
        app.menuBars.menuBarItems["ProxyCat"].firstMatch.click()
        app.menuItems["设置…"].firstMatch.click()
        let appearance = app.buttons["settings.appearance"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        appearance.click()
        let settings = app.windows.containing(.colorWell, identifier: "settings.themeColor").firstMatch
        let back = settings.toolbars.buttons["返回"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        XCTAssertLessThan(back.frame.midX, settings.frame.minX + settings.frame.width / 3)
        back.click()
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
    }

    private func launchInChinese() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.windows["main"].waitForExistence(timeout: 10))
        return app
    }
}
