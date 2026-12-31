import Network
import XCTest

@MainActor
final class RemoteProfileEditingUITests: XCTestCase {
    func testOnlyEditingSubscriptionContentRequiresOverwriteWarning() throws {
        let server = try startProfileServer()
        defer { server.cancel() }
        let port = try XCTUnwrap(server.port)
        let name = "Remote-" + UUID().uuidString.prefix(8)
        let app = launchEnglish()

        let profiles = app.tabBars.buttons["Profiles"]
        app.selectTab(profiles)
        app.navigationBars.buttons["Add"].tap()
        app.buttons["Download from URL"].tap()
        let url = app.textFields["https://example.com/sub"]
        XCTAssertTrue(url.waitForExistence(timeout: 5))
        url.tap()
        url.typeText("http://127.0.0.1:\(port.rawValue)/\(name).yaml")
        let automaticUpdates = app.switches["profile.download.automaticUpdates"]
        app.setSwitch(automaticUpdates, to: "0", scroll: false)
        app.navigationBars.buttons["Save"].tap()

        let row = app.profileRow(named: name)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        addTeardownBlock { @MainActor in
            app.terminate()
            app.launch()
            guard profiles.waitForExistence(timeout: 15) else { return }
            profiles.tap()
            app.deleteProfile(named: name)
        }

        let warning = app.alerts["Edit Remote Profile?"]
        let editors: [(action: String, screen: XCUIElement, close: String)] = [
            ("Edit", app.textViews["profileEditor.yaml"], "Cancel"),
            ("Manage Nodes", app.navigationBars["Manage Nodes"], "Done"),
        ]
        for editor in editors {
            row.press(forDuration: 1)
            app.buttons[editor.action].tap()
            XCTAssertTrue(warning.waitForExistence(timeout: 5), editor.action)
            XCTAssertTrue(warning.staticTexts["The next update will overwrite your local changes to this profile."].exists)
            warning.buttons["Cancel"].tap()
            XCTAssertFalse(editor.screen.exists)

            row.press(forDuration: 1)
            app.buttons[editor.action].tap()
            XCTAssertTrue(warning.waitForExistence(timeout: 5), editor.action)
            warning.buttons["Continue Editing"].tap()
            XCTAssertTrue(editor.screen.waitForExistence(timeout: 5), editor.action)
            app.navigationBars.buttons[editor.close].tap()
        }

        // A scope is a separate file. Editing it never rewrites the subscription.
        row.press(forDuration: 1)
        app.buttons["Surge Modules"].tap()
        let modules = app.navigationBars["Surge Modules"]
        XCTAssertTrue(modules.waitForExistence(timeout: 5))
        XCTAssertFalse(warning.exists)
        modules.buttons["Done"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
    }

    private func startProfileServer() throws -> NWListener {
        let queue = DispatchQueue(label: "RemoteProfileEditingUITests.server")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "Fixture HTTP server ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        let yaml = "mixed-port: 7890\n"
        let response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(yaml.utf8.count)\r\nConnection: close\r\n\r\n\(yaml)".utf8)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        return listener
    }
}
