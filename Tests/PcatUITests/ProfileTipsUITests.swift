import XCTest

@MainActor
final class ProfileTipsUITests: XCTestCase {
    func testProfileTipsCanBeHiddenAndStayHiddenAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()

        let profiles = app.tabBars.buttons.element(boundBy: 1)
        let settings = app.tabBars.buttons.element(boundBy: 3)
        let tip = app.staticTexts["提示"]

        func openPreferences() {
            XCTAssertTrue(settings.waitForExistence(timeout: 15))
            settings.tap()
            app.buttons["settings.profiles"].tap()
        }

        let toggle = app.switches["settings.showProfileTips"]
        openPreferences()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let startedEnabled = toggle.value as? String == "1"
        if !startedEnabled { tapSwitchControl(toggle) }
        profiles.tap()
        assertTipIsVisible(in: app)

        // Each tab keeps its navigation stack while the app is running.
        settings.tap()
        tapSwitchControl(toggle)
        XCTAssertEqual(toggle.value as? String, "0")
        profiles.tap()
        XCTAssertFalse(tip.exists)

        app.terminate()
        app.launch()
        profiles.tap()
        XCTAssertTrue(app.navigationBars["配置"].waitForExistence(timeout: 5))
        XCTAssertFalse(tip.exists)

        openPreferences()
        XCTAssertEqual(toggle.value as? String, "0")
        tapSwitchControl(toggle)
        profiles.tap()
        assertTipIsVisible(in: app)
        if !startedEnabled {
            settings.tap()
            tapSwitchControl(toggle)
        }
    }

    private func assertTipIsVisible(in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["提示"].waitForExistence(timeout: 5))

        let message = app.staticTexts["profiles.tip.message"]
        XCTAssertTrue(message.exists)
        XCTAssertFalse(message.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        switch message.label {
        case "可以添加以下规则让推送服务也走代理：":
            let yaml = app.staticTexts.matching(
                NSPredicate(
                    format: "label CONTAINS %@ AND label CONTAINS %@",
                    "- DOMAIN-SUFFIX,push.apple.com,PROXY",
                    "- DOMAIN-SUFFIX,akadns.net,PROXY"
                )
            ).firstMatch
            XCTAssertTrue(yaml.exists)
        case "要让某个域名及其子域名直连，把这条 DOMAIN-SUFFIX 规则放在 rules 列表的 MATCH 之前。":
            let yaml = app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "- DOMAIN-SUFFIX,example.com,DIRECT")
            ).firstMatch
            XCTAssertTrue(yaml.exists)
        default:
            return
        }
    }

    private func tapSwitchControl(_ toggle: XCUIElement) {
        let control = toggle.switches.firstMatch
        if control.exists {
            control.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
    }
}
