import Foundation
import Observation

/// Only the visible Statistics screen reads the archive. Serialize preference
/// changes and discard reads started before a clear or privacy change.
@MainActor @Observable
public final class TrafficAnalysisStore {
    public private(set) var analysis = TrafficAnalysis.empty
    public private(set) var isUpdating = false
    public private(set) var hasLoaded = false
    public var errorMessage: String?

    @ObservationIgnored private var revision = 0

    public init() {}

    public func refresh() async {
        guard !isUpdating else { return }
        revision &+= 1
        let expected = revision
        do {
            let snapshot = try await Task.detached(priority: .utility) {
                try TrafficAnalysis.load(directory: TrafficAnalysisCollector.directory)
            }.value
            guard revision == expected, !Task.isCancelled else { return }
            if analysis != snapshot { analysis = snapshot }
            hasLoaded = true
        } catch {
            guard revision == expected, !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func configure(domains: Bool, reset: Bool = false) async -> Bool {
        guard !isUpdating else { return false }
        isUpdating = true
        revision &+= 1
        let success: Bool
        do {
            try await Task.detached(priority: .userInitiated) {
                try TrafficAnalysisCollector.configure(domains: domains, reset: reset)
            }.value
            if reset || !domains { analysis = .empty }
            success = true
        } catch {
            errorMessage = error.localizedDescription
            success = false
        }
        isUpdating = false
        await refresh()
        return success
    }
}
