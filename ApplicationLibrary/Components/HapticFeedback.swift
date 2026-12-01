#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
enum HapticFeedback {
    case impact, selection, success, error

    func play() {
        #if os(iOS)
        switch self {
        case .impact:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .selection:
            UISelectionFeedbackGenerator().selectionChanged()
        case .success:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .error:
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
        #elseif os(macOS)
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        #endif
    }
}
