import XCTest

@MainActor
extension XCTestCase {
    func launchEnglish() -> XCUIApplication {
        launchApp(languages: "(en)", locale: "en_US")
    }

    func launchSimplifiedChinese(environment: [String: String] = [:]) -> XCUIApplication {
        launchApp(languages: "(zh-Hans)", locale: "zh_CN", environment: environment)
    }

    private func launchApp(
        languages: String,
        locale: String,
        environment: [String: String] = [:]
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", languages, "-AppleLocale", locale]
        for (key, value) in environment {
            app.launchEnvironment[key] = value
        }
        app.launch()
        return app
    }
}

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

    func replaceText(_ value: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitForExistence(timeout: 5), file: file, line: line)
        tap()
        typeKey("a", modifierFlags: .command)
        typeText(value)
    }

    func dismissUsingButton(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        // The underlying list can already be in the accessibility tree
        // while the alert or editor is still intercepting taps.
        let button = buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 5), file: file, line: line)
        button.tap()
        if waitForNonExistence(timeout: 3) { return }
        if button.isHittable { button.tap() }
        XCTAssertTrue(waitForNonExistence(timeout: 5), file: file, line: line)
    }
}

@MainActor
extension XCUIApplication {
    // MARK: - Navigation & scrolling

    func selectTab(_ tab: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(tab.waitForExistence(timeout: 15), file: file, line: line)
        for _ in 0..<3 {
            if tab.isSelected { return }
            tab.tap()
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isSelected == YES"),
                object: tab
            )
            if XCTWaiter.wait(for: [selected], timeout: 3) == .completed { return }
        }
        XCTAssertTrue(tab.isSelected, "Failed to switch to tab \(tab.label)", file: file, line: line)
    }

    func selectTab(named title: String, file: StaticString = #filePath, line: UInt = #line) {
        selectTab(tabBars.buttons[title], file: file, line: line)
    }

    func scrollTo(
        _ element: XCUIElement,
        towardTop: Bool = false,
        maxAttempts: Int = 10,
        requireHittable: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let window = windows.firstMatch
        for _ in 0..<maxAttempts {
            if element.exists && element.isHittable { return }
            if element.waitForExistence(timeout: 0.5), element.isHittable { return }
            guard window.exists else { break }
            let hasKeyboard = keyboards.firstMatch.exists
            let startY: CGFloat = towardTop ? (hasKeyboard ? 0.22 : 0.30) : (hasKeyboard ? 0.48 : 0.72)
            let endY: CGFloat = towardTop ? (hasKeyboard ? 0.48 : 0.74) : (hasKeyboard ? 0.20 : 0.28)
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
            from.press(forDuration: 0.12, thenDragTo: to)
        }
        if requireHittable {
            XCTAssertTrue(element.isHittable, "Could not reach \(element.identifier)", file: file, line: line)
        }
    }

    /// Finds a visible, hittable element matching `query`, scrolling if needed.
    /// Avoids `hittable` in `NSPredicate` (which XCUITest rejects with
    /// `XCTElementQueryInvalidPredicate`) while skipping obscured elements
    /// behind modal sheets.
    @discardableResult
    func waitForHittableMatch(
        in query: XCUIElementQuery,
        timeout: TimeInterval = 8,
        scroll: Bool = true,
        towardTop: Bool = false,
        description: String = "matching element",
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        var drags = 0
        var waitedBeforeScroll = false
        while true {
            if let hit = query.allElementsBoundByIndex.first(where: { $0.exists && $0.isHittable }) {
                return hit
            }
            if Date() >= deadline { break }
            if !waitedBeforeScroll {
                waitedBeforeScroll = true
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                continue
            }
            if scroll && drags < 8 {
                let window = windows.firstMatch
                if window.exists {
                    let hasKeyboard = keyboards.firstMatch.exists
                    let startY: CGFloat = towardTop ? (hasKeyboard ? 0.22 : 0.30) : (hasKeyboard ? 0.48 : 0.72)
                    let endY: CGFloat = towardTop ? (hasKeyboard ? 0.48 : 0.74) : (hasKeyboard ? 0.20 : 0.28)
                    let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
                    let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
                    from.press(forDuration: 0.12, thenDragTo: to)
                    drags += 1
                    continue
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("Timed out waiting for hittable \(description)", file: file, line: line)
        return query.firstMatch
    }

    func dismissKeyboardIfPresent(via field: XCUIElement) {
        let keyboard = keyboards.firstMatch
        if keyboard.exists {
            field.typeText("\n")
            _ = keyboard.waitForNonExistence(timeout: 3)
        }
    }

    // MARK: - Switches & alerts

    func tapSwitch(_ toggle: XCUIElement, scroll: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        if scroll { scrollTo(toggle) }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), file: file, line: line)
        let control = toggle.switches.firstMatch
        if control.exists {
            control.tap()
        } else if toggle.frame.width <= 80 {
            toggle.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
    }

    func setSwitch(
        _ toggle: XCUIElement,
        to value: String,
        scroll: Bool = true,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if scroll { scrollTo(toggle) }
        XCTAssertTrue(toggle.waitForExistence(timeout: timeout), file: file, line: line)
        for _ in 0..<2 {
            if toggle.value as? String == value { return }
            tapSwitch(toggle, scroll: false, file: file, line: line)
            let updated = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value),
                object: toggle
            )
            if XCTWaiter.wait(for: [updated], timeout: timeout) == .completed { return }
        }
        XCTAssertEqual(toggle.value as? String, value, file: file, line: line)
    }

    func dismissAlert(
        titled title: String,
        containing substring: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let alert = alerts[title]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "Expected alert '\(title)'", file: file, line: line)
        let message = alert.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", substring)
        ).firstMatch
        XCTAssertTrue(
            message.waitForExistence(timeout: 5),
            "Expected alert '\(title)' to contain '\(substring)'",
            file: file,
            line: line
        )
        alert.dismissUsingButton("OK", file: file, line: line)
    }

    // MARK: - Profiles

    func saveNewProfile(named name: String, yaml: String, file: StaticString = #filePath, line: UInt = #line) {
        navigationBars.buttons["Add"].tap()
        buttons["New / Paste YAML"].tap()
        textFields["profileEditor.name"].enterFixtureText(name, file: file, line: line)
        textViews["profileEditor.yaml"].enterFixtureText(yaml, file: file, line: line)
        navigationBars["New Profile"].dismissUsingButton("Save", file: file, line: line)
    }

    func profileRow(named name: String) -> XCUIElement {
        descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
    }

    @discardableResult
    func createProfile(
        named name: String,
        yaml: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        saveNewProfile(named: name, yaml: yaml, file: file, line: line)
        let row = profileRow(named: name)
        // The list creates rows lazily when other profiles fill the screen.
        scrollTo(row)
        XCTAssertTrue(row.waitForExistence(timeout: 15), "Missing saved profile: \(name)", file: file, line: line)
        return row
    }

    func activeProfileIdentifier() -> String? {
        let selected = descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND selected == YES")
        ).firstMatch
        return selected.exists ? selected.identifier : nil
    }

    func activateProfile(_ row: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        scrollTo(row)
        for _ in 0..<3 {
            if row.isSelected { return }
            row.tap()
            let selected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "isSelected == YES"),
                object: row
            )
            if XCTWaiter.wait(for: [selected], timeout: 5) == .completed { return }
        }
        XCTAssertTrue(row.isSelected, file: file, line: line)
    }

    func restoreActiveProfile(id: String?) {
        guard let id else { return }
        let previous = descendants(matching: .any).matching(identifier: id).firstMatch
        scrollTo(previous)
        if previous.exists && !previous.isSelected {
            previous.tap()
        }
    }

    func deleteProfile(named name: String) {
        let target = profileRow(named: name)
        scrollTo(target)
        guard target.exists else { return }
        target.swipeLeft()
        let delete = buttons["Delete"]
        if delete.waitForExistence(timeout: 3) {
            delete.tap()
            _ = target.waitForNonExistence(timeout: 5)
        }
    }

    // MARK: - Surge modules

    func moduleRow(named name: String) -> XCUIElement {
        buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'modules.row.' AND label CONTAINS %@", name)
        ).firstMatch
    }

    func chooseModuleAction(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let add = buttons["modules.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), file: file, line: line)
        // An empty list already contains these actions. Opening the menu
        // then exposes two buttons with the same label to XCUITest.
        let action = buttons[title]
        if !action.exists { add.tap() }
        XCTAssertTrue(action.waitForExistence(timeout: 5), file: file, line: line)
        action.tap()
    }

    func deleteTestModule(_ row: XCUIElement, named name: String, file: StaticString = #filePath, line: UInt = #line) {
        let alert = alerts["Delete Module?"]
        let delete = buttons["Delete"]
        scrollTo(row)
        row.swipeLeft()
        XCTAssertTrue(delete.waitForExistence(timeout: 5), file: file, line: line)
        delete.tap()
        // A tap during the swipe animation can close the row without opening the alert.
        if !alert.waitForExistence(timeout: 3), !alerts.firstMatch.exists, !delete.exists {
            row.swipeLeft()
            XCTAssertTrue(delete.waitForExistence(timeout: 5), file: file, line: line)
            delete.tap()
        }
        guard alert.staticTexts[name].waitForExistence(timeout: 5) else {
            return XCTFail("Could not confirm deletion of the test module \(name)", file: file, line: line)
        }
        alert.dismissUsingButton("Delete", file: file, line: line)
        if row.waitForNonExistence(timeout: 3) { return }
        // Deleting an enabled module while another enabled module remains requires review.
        let reviewBar = navigationBars["Review Effective Rules"]
        if reviewBar.waitForExistence(timeout: 5) {
            approveModuleReviewSheet(dismissesEditor: false, file: file, line: line)
        }
        XCTAssertTrue(row.waitForNonExistence(timeout: 8), file: file, line: line)
    }

    func approveModuleReviewSheet(
        expecting expectedTexts: [String] = [],
        dismissesEditor: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let reviewBar = navigationBars["Review Effective Rules"]
        XCTAssertTrue(reviewBar.waitForExistence(timeout: 10), "Review sheet did not appear", file: file, line: line)
        let apply = buttons["module.apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5), file: file, line: line)
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == YES"),
            object: apply
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [ready], timeout: 10),
            .completed,
            "Apply button did not become enabled in review sheet",
            file: file,
            line: line
        )
        for text in expectedTexts {
            let query = staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text))
            waitForHittableMatch(in: query, timeout: 8, description: "review text '\(text)'", file: file, line: line)
        }
        apply.tap()
        XCTAssertTrue(reviewBar.waitForNonExistence(timeout: 10), "Review sheet did not dismiss", file: file, line: line)
        if dismissesEditor {
            XCTAssertTrue(
                navigationBars["Surge Module"].waitForNonExistence(timeout: 10),
                "Module editor did not dismiss after applying review",
                file: file,
                line: line
            )
        }
    }
}
