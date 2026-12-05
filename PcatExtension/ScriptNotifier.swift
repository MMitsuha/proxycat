import Foundation
import Libmihomo
import Library
import UserNotifications

/// Pass script notifications to the OS without blocking a packet-tunnel VM.
final class ScriptNotifier: NSObject, LibmihomoScriptNotifierProtocol {
    private let pending = DispatchSemaphore(value: 8)
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Pcat.PcatExtension", category: "ScriptNotifier")

    func enqueue(_ title: String?, body: String?) -> Bool {
        guard let title, let body, pending.wait(timeout: .now()) == .success else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [pending] error in
            pending.signal()
            if let error {
                Self.logger.warning("Could not schedule script notification (code \((error as NSError).code))")
            }
        }
        return true
    }

    static func install() {
        LibmihomoSetScriptNotifier(ScriptNotifier())
    }

    static func uninstall() {
        LibmihomoSetScriptNotifier(nil)
    }
}
