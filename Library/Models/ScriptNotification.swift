import Foundation
import Observation
import UserNotifications

/// The tunnel sends attachments to the OS, never back through the tap payload.
public struct ScriptNotification: Decodable, Sendable {
    public let token: String
    public let title: String
    public let subtitle: String?
    public let body: String
    public let openURL: String?
    public let clipboard: String?
    public let mediaURL: String?
    public let mediaBase64: String?
    public let sound: Bool

    public static let category = "io.proxycat.script"
    static let maxMediaBytes = 1 << 20

    public func content() -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle ?? ""
        content.body = body
        content.categoryIdentifier = Self.category
        if sound { content.sound = .default }
        var metadata = ["receipt": token]
        if let openURL, let link = try? ModuleResourceFetcher.checkedURL(openURL) {
            metadata["link"] = link.absoluteString
        }
        if let clipboard, !clipboard.isEmpty { metadata["text"] = clipboard }
        content.userInfo = metadata
        return content
    }

    func mediaData() async throws -> Data? {
        if var encoded = mediaBase64 {
            if encoded.hasPrefix("data:"), let comma = encoded.firstIndex(of: ",") {
                encoded = String(encoded[encoded.index(after: comma)...])
            }
            guard encoded.utf8.count <= 400 * 1024, let bytes = Data(base64Encoded: encoded) else { return nil }
            return bytes
        }
        guard let mediaURL else { return nil }
        let url = try ModuleResourceFetcher.checkedURL(mediaURL)
        // Media URLs were checked against network-hosts in the originating VM.
        // Never follow the approved origin to an unrelated redirect target.
        return try await ModuleResourceFetcher.fetch(url, limit: Self.maxMediaBytes, automatic: true)
    }

    public static func imageFile(_ data: Data, in directory: URL) throws -> URL? {
        guard data.count <= maxMediaBytes else { return nil }
        let ext: String
        if data.starts(with: [137,80,78,71,13,10,26,10]) {
            ext = "png"
        } else if data.starts(with: [255,216,255]) {
            ext = "jpg"
        } else if data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8) {
            ext = "gif"
        } else {
            return nil
        }
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try data.write(to: url, options: .atomic)
        return url
    }

    public func deliver() async throws {
        let content = content()
        let center = UNUserNotificationCenter.current()
        if let data = try? await mediaData(),
           let url = try? Self.imageFile(data, in: FileManager.default.temporaryDirectory) {
            defer { try? FileManager.default.removeItem(at: url) }
            if let attachment = try? UNNotificationAttachment(identifier: token, url: url) {
                content.attachments = [attachment]
                do {
                    try await center.add(UNNotificationRequest(identifier: token, content: content, trigger: nil))
                    return
                } catch {
                    content.attachments = []
                }
            }
        }
        try await center.add(UNNotificationRequest(identifier: token, content: content, trigger: nil))
    }
}

public struct ScriptNotificationTap: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let body: String
    public let link: URL?
    public let text: String?

    public init?(_ content: UNNotificationContent) {
        guard content.categoryIdentifier == ScriptNotification.category,
              let token = content.userInfo["receipt"] as? String, !token.isEmpty, token.utf8.count <= 128 else { return nil }
        id = token
        title = content.title
        body = [content.subtitle, content.body].filter { !$0.isEmpty }.joined(separator: "\n")
        link = (content.userInfo["link"] as? String).flatMap { try? ModuleResourceFetcher.checkedURL($0) }
        text = content.userInfo["text"] as? String
    }
}

@MainActor @Observable
public final class ScriptNotificationInbox {
    public static let shared = ScriptNotificationInbox()
    public var detail: ScriptNotificationTap?
    public private(set) var pending: [String] = []

    public func receive(_ tap: ScriptNotificationTap) {
        if tap.link != nil || tap.text != nil { detail = tap }
        if !pending.contains(tap.id) {
            if pending.count == 32 { pending.removeFirst() }
            pending.append(tap.id)
        }
    }

    public func take(_ id: String) -> Bool {
        guard pending.first == id else { return false }
        pending.removeFirst()
        return true
    }
}
