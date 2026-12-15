import Foundation
import Testing
import UserNotifications
@testable import Library

@MainActor
struct ScriptNotificationTests {
    @Test func tapRetainsActionsWithoutEmbeddingImage() async throws {
        let data = Data(#"{"token":"receipt","title":"Daily","subtitle":"Status","body":"Done","openURL":"https://example.org/","clipboard":"copy","sound":true,"mediaBase64":"data:image/png;base64,iVBORw0KGgo="}"#.utf8)
        let notice = try JSONDecoder().decode(ScriptNotification.self, from: data)
        let content = notice.content()
        #expect(content.sound != nil)
        #expect(content.userInfo["mediaBase64"] == nil)
        let tap = try #require(ScriptNotificationTap(content))
        #expect(tap.text == "copy")
        #expect(tap.link?.host == "example.org")
        #expect(tap.body == "Status\nDone")
        let inbox = ScriptNotificationInbox()
        inbox.receive(tap)
        inbox.receive(tap)
        #expect(inbox.detail?.id == "receipt")
        #expect(inbox.take("receipt"))
        #expect(!inbox.take("receipt"))
        let image = try #require(try await notice.mediaData())
        let file = try #require(try ScriptNotification.imageFile(image, in: FileManager.default.temporaryDirectory))
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(file.pathExtension == "png")
    }

    @Test func unknownNotificationsAndUnsafeActionsAreIgnored() throws {
        let other = UNMutableNotificationContent()
        other.userInfo = ["receipt": "not-a-module"]
        #expect(ScriptNotificationTap(other) == nil)
        let data = Data(#"{"token":"receipt","title":"T","body":"B","openURL":"file:///etc/test","sound":false}"#.utf8)
        let content = try JSONDecoder().decode(ScriptNotification.self, from: data).content()
        let tap = try #require(ScriptNotificationTap(content))
        #expect(tap.link == nil)
        #expect(try ScriptNotification.imageFile(Data([0,1,2]), in: FileManager.default.temporaryDirectory) == nil)
    }
}
