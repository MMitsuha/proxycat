import Foundation
import Libmihomo

/// Merges several profile YAML documents into one with the embedded
/// mihomo parser (see libmihomo's `MergeProfiles`). The first source
/// supplies the base document; the merge combines proxies, proxy groups,
/// proxy providers, routing rules and the MITM block across the rest.
public enum ProfileMerge {
    /// Merges two or more YAML documents. Throws the parser's error when
    /// a source is malformed, a combined field depends on YAML inheritance,
    /// or one MITM block cannot represent the selected interception scopes.
    public static func merge(sources: [String]) throws -> String {
        guard sources.count >= 2 else {
            throw ProfileMergeError.notEnoughProfiles
        }
        let input = try JSONEncoder().encode(sources)
        var error: NSError?
        let result = LibmihomoMergeProfiles(input, &error)
        if let error, LibmihomoIsMergeRuleScopeError(error) { throw ProfileMergeError.ruleScope }
        if let error { throw error }
        guard let result, !result.isEmpty else {
            throw ProfileMergeError.emptyResult
        }
        return String(decoding: result, as: UTF8.self)
    }
}

public enum ProfileMergeError: LocalizedError {
    case notEnoughProfiles
    case emptyResult
    case ruleScope

    public var errorDescription: String? {
        switch self {
        case .notEnoughProfiles:
            return String(localized: "Select at least two profiles to merge.", bundle: .main)
        case .emptyResult:
            return String(localized: "Merging produced an empty configuration.", bundle: .main)
        case .ruleScope:
            return String(localized: "Merging would apply MITM rules to additional traffic. Check the domains, ports and encrypted SNI settings.", bundle: .main)
        }
    }
}
