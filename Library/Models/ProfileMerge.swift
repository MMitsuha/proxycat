import Foundation

/// Combine local nodes, groups, providers and rules in source order.
/// The first document supplies settings. ProfileStore imports the result
/// under a fresh identity, independent of either source's module grants.
public enum ProfileMerge {
    public static func merge(sources: [String]) throws -> String {
        guard sources.count >= 2 else { throw ProfileMergeError.notEnoughProfiles }
        let result: String = try CoreBridge.call("nodes.merge", ["sources": sources])
        guard !result.isEmpty else { throw ProfileMergeError.emptyResult }
        return result
    }
}

public enum ProfileMergeError: LocalizedError {
    case notEnoughProfiles
    case emptyResult

    public var errorDescription: String? {
        switch self {
        case .notEnoughProfiles:
            return String(localized: "Select at least two profiles to merge.", bundle: .main)
        case .emptyResult:
            return String(localized: "Merging produced an empty configuration.", bundle: .main)
        }
    }
}
