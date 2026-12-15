import Foundation
import Libmihomo
import Library
import UserNotifications

/// Pass script notifications to the OS without blocking a packet-tunnel VM.
final class ScriptNotifier: NSObject, LibmihomoRichScriptNotifierProtocol {
    private let pending = DispatchSemaphore(value: 8)
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Pcat.PcatExtension", category: "ScriptNotifier")

    func post(_ payload: String?) -> Bool {
        guard let payload, pending.wait(timeout: .now()) == .success else { return false }
        Task.detached(priority: .utility) { [pending] in
            defer { pending.signal() }
            do {
                let notification = try JSONDecoder().decode(ScriptNotification.self, from: Data(payload.utf8))
                try await notification.deliver()
            } catch {
                Self.logger.warning("Could not schedule script notification (code \((error as NSError).code))")
            }
        }
        return true
    }

    static func install() {
        LibmihomoSetRichScriptNotifier(ScriptNotifier())
    }

    static func uninstall() {
        LibmihomoSetRichScriptNotifier(nil)
    }
}
