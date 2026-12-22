import UIKit
import XCTest

@MainActor
final class ProfileNodesUITests: XCTestCase {
    func testImportEditAndReopenNode() throws {
        let (app, row) = createProfile()
        openNodes(for: row, in: app)
        let authority = Data(":17ca6a90-a74a-4c9b-b210-114056d92304@edge.example:443".utf8).base64EncodedString()
        UIPasteboard.general.string = "vless://\(authority)?remarks=Imported&tls=1&peer=front.example&udp=1&xtls=2&pbk=ppQ9FwLrLIa0AOrp1WvcyiaQ37vg2WSy_CD4bIdiTUw&sid=001122334455"
        app.buttons["Add Node"].tap()
        let paste = app.buttons["node.link.paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        XCTAssertFalse(app.secureTextFields["Node share link"].exists)
        paste.tap()
        let name = app.textFields["node.field.name"]
        let filled = expectation(for: NSPredicate(format: "value == %@", "Imported"), evaluatedWith: name)
        wait(for: [filled], timeout: 5)
        let save = app.navigationBars.buttons["Save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        let node = app.buttons["profileNode.Imported"]
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        node.tap()
        let host = app.textFields["node.field.server"]
        XCTAssertEqual(host.value as? String, "edge.example")
        host.tap()
        host.typeText("updated")
        let editedHost = try XCTUnwrap(host.value as? String)
        XCTAssertTrue(editedHost.contains("updated"))
        save.tap()
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        app.navigationBars.buttons["Done"].tap()
        openNodes(for: row, in: app)
        node.tap()
        XCTAssertEqual(host.value as? String, editedHost)
    }

    func testDirectNodeSavesExplicitFalseOption() throws {
        let (app, row) = createProfile()
        openNodes(for: row, in: app)
        app.buttons["Add Node"].tap()
        app.buttons["node.protocol"].tap()
        let direct = app.buttons.matching(NSPredicate(format: "label ==[c] %@", "direct")).firstMatch
        XCTAssertTrue(direct.waitForExistence(timeout: 5))
        direct.tap()

        // Add the option before typing the name so the keyboard does not cover the picker.
        addOption("tfo", in: app)

        let name = app.textFields["node.field.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Local route")
        let save = app.navigationBars.buttons["Save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()

        let node = app.buttons["profileNode.Local route"]
        XCTAssertTrue(node.waitForExistence(timeout: 15))
        app.navigationBars.buttons["Done"].tap()

        // Check the serialized profile to distinguish explicit false from an omitted key.
        row.press(forDuration: 1)
        app.buttons["Edit"].tap()
        let editor = app.textViews["profileEditor.yaml"]
        let saved = expectation(
            for: NSPredicate(format: "value CONTAINS %@", "tfo: false"),
            evaluatedWith: editor
        )
        wait(for: [saved], timeout: 10)
        app.navigationBars.buttons["Cancel"].tap()

        openNodes(for: row, in: app)
        node.tap()
        let toggle = app.switches["node.field.tfo"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
    }

    func testAddWebSocketOptionsAndReopenPath() throws {
        let yaml = "proxies: [{name: WebSocket, type: trojan, server: edge.example, port: 443, password: demo, network: ws}]"
        let (app, row) = createProfile(yaml: yaml)
        openNodes(for: row, in: app)
        let node = app.buttons["profileNode.WebSocket"]
        node.tap()
        addOption("ws-opts", in: app)

        let options = app.buttons["node.field.ws-opts"]
        options.tap()
        app.buttons["node.option.addChild"].tap()
        let pathOption = app.buttons["node.child.path"]
        XCTAssertTrue(pathOption.waitForExistence(timeout: 5))
        pathOption.tap()
        let input = app.descendants(matching: .any).matching(identifier: "node.option.input.path").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("/ui-socket")
        app.navigationBars["path"].buttons["Apply"].tap()
        app.navigationBars["ws-opts"].buttons["Apply"].tap()
        app.navigationBars.buttons["Save"].tap()
        XCTAssertTrue(node.waitForExistence(timeout: 15))
        app.navigationBars.buttons["Done"].tap()

        openNodes(for: row, in: app)
        node.tap()
        options.tap()
        app.buttons["node.option.path"].tap()
        XCTAssertEqual(input.value as? String, "/ui-socket")
    }

    func testOptionControlsLeaveSpaceForRemoval() throws {
        let yaml = "proxies: [{name: Layout, type: vless, server: edge.example, port: 443, uuid: 17ca6a90-a74a-4c9b-b210-114056d92304, tls: true, servername: node.example, udp: true, network: tcp, ws-opts: {path: /socket}}]"
        let (app, row) = createProfile(yaml: yaml)
        openNodes(for: row, in: app)
        let node = app.buttons["profileNode.Layout"]
        node.tap()

        let uuidLabel = app.staticTexts["UUID"]
        let uuidField = app.secureTextFields["node.field.uuid"]
        XCTAssertTrue(uuidField.waitForExistence(timeout: 5))
        XCTAssertTrue(uuidLabel.exists)
        XCTAssertEqual(uuidLabel.frame.midY, uuidField.frame.midY, accuracy: 2, "Keep the UUID label and field on one row")
        XCTAssertGreaterThanOrEqual(uuidField.frame.minX, uuidLabel.frame.maxX)

        let serverName = app.textFields["node.field.servername"]
        XCTAssertTrue(serverName.waitForExistence(timeout: 5))
        app.swipeUp()
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Node Options Spacing"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let detail = app.buttons["node.field.ws-opts"]
        XCTAssertTrue(detail.isHittable)
        let screenOrigin = app.coordinate(withNormalizedOffset: .zero)
        screenOrigin.withOffset(CGVector(dx: app.frame.width / 2, dy: detail.frame.midY)).tap()
        XCTAssertFalse(app.navigationBars["ws-opts"].exists, "Row whitespace opened the option editor")
        detail.tap()
        let detailSheet = app.navigationBars["ws-opts"]
        XCTAssertTrue(detailSheet.waitForExistence(timeout: 5))
        detailSheet.buttons["Cancel"].tap()

        let tls = app.switches["node.field.tls"]
        screenOrigin.withOffset(CGVector(dx: app.frame.width / 2, dy: tls.frame.midY)).tap()
        XCTAssertEqual(tls.value as? String, "1", "Row whitespace toggled TLS")
        let network = app.buttons["node.field.network"]
        screenOrigin.withOffset(CGVector(dx: app.frame.width / 2, dy: network.frame.midY)).tap()
        XCTAssertFalse(app.buttons["ws"].exists, "Row whitespace opened the network picker")
        network.tap()
        let webSocket = app.buttons["ws"]
        XCTAssertTrue(webSocket.waitForExistence(timeout: 5))
        webSocket.tap()

        let tlsRemove = app.buttons["node.remove.tls"]
        let udpRemove = app.buttons["node.remove.udp"]
        XCTAssertLessThanOrEqual(udpRemove.frame.midY - tlsRemove.frame.midY, 50)

        let coordinateTolerance: CGFloat = 0.000001
        for key in ["tls", "udp", "network", "servername"] {
            let control = app.descendants(matching: .any).matching(identifier: "node.field.\(key)").firstMatch
            let remove = app.buttons["node.remove.\(key)"]
            XCTAssertTrue(control.isHittable, key)
            XCTAssertTrue(remove.isHittable, key)
            XCTAssertGreaterThanOrEqual(remove.frame.minX - control.frame.maxX, 10 - coordinateTolerance, key)
            XCTAssertGreaterThanOrEqual(remove.frame.width, 44 - coordinateTolerance, key)
            XCTAssertGreaterThanOrEqual(remove.frame.height, 44 - coordinateTolerance, key)
        }

        app.buttons["node.remove.servername"].tap()
        XCTAssertTrue(serverName.waitForNonExistence(timeout: 5))
        app.navigationBars.buttons["Save"].tap()
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        node.tap()
        XCTAssertTrue(app.buttons["node.options.add"].waitForExistence(timeout: 5))
        XCTAssertFalse(serverName.exists)
        XCTAssertEqual(app.switches["node.field.tls"].value as? String, "1")
    }

    private func addOption(_ key: String, in app: XCUIApplication) {
        let add = app.buttons["node.options.add"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        // The Profiles search field stays in the accessibility tree behind the sheet.
        let search = app.searchFields["Search options"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText(key)
        app.buttons["node.add.\(key)"].tap()
    }

    private func openNodes(for row: XCUIElement, in app: XCUIApplication) {
        row.press(forDuration: 1)
        app.buttons["Manage Nodes"].tap()
    }

    private func createProfile(yaml: String? = nil) -> (XCUIApplication, XCUIElement) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let profiles = app.tabBars.buttons["Profiles"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 15))
        profiles.tap()
        app.navigationBars.buttons["Add"].tap()
        app.buttons["New / Paste YAML"].tap()
        let name = "Node UI " + UUID().uuidString.prefix(8)
        let nameField = app.textFields["profileEditor.name"]
        nameField.tap()
        nameField.typeKey("a", modifierFlags: .command)
        nameField.typeText(name)
        if let yaml {
            let editor = app.textViews["profileEditor.yaml"]
            editor.tap()
            editor.typeKey("a", modifierFlags: .command)
            editor.typeText(yaml)
        }
        app.navigationBars.buttons["Save"].tap()
        let row = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'profile.row.' AND label CONTAINS %@", name)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            profiles.tap()
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.swipeLeft()
            app.buttons["Delete"].tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        }
        return (app, row)
    }
}
