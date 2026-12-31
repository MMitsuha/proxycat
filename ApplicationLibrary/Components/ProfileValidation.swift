import SwiftUI

/// Result of running meow-rs's YAML parser on a profile candidate.
/// `pristine` is the UI's "not yet validated" state, not a parser outcome.
enum ProfileValidation: Equatable {
    case pristine
    case ok
    case failed(String)
}

/// Form footer that surfaces a `ProfileValidation`.
struct ProfileValidationFooter: View {
    let validation: ProfileValidation
    let pristineHint: LocalizedStringKey

    var body: some View {
        switch validation {
        case .pristine:
            Text(pristineHint)
        case .ok:
            Label("Configuration looks valid.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case let .failed(message):
            Label {
                Text(message)
                    .font(.caption.monospaced())
            } icon: {
                Image(systemName: "xmark.octagon.fill")
            }
            .foregroundStyle(.red)
        }
    }
}
