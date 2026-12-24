import Foundation
import Libmihomo

/// A local, read-only check of one saved profile, before module overlays.
public enum ProfileDoctor {
    public enum Severity: CaseIterable, Hashable, Sendable {
        case error, warning, info
    }

    public struct Finding: Decodable, Sendable, Equatable {
        public enum Code: String, Decodable, Sendable {
            case invalidYAML, invalidDefinition, duplicateName, missingTarget, missingProvider, missingSubRule
            case invalidRule, duplicateRule, shadowedRule, unusedNode, unusedGroup
            case override, controller, managedTunnel, invalidRoutes, scopedRoutes, ignoredRoute
        }

        public let code: Code
        /// One-based YAML source location. Zero means the parser had no location.
        public let line: Int
        public let relatedLine: Int?
        public let subject: String?
        public let value: String?

        public var severity: Severity {
            switch code {
            case .invalidYAML, .invalidDefinition, .duplicateName, .missingTarget, .missingProvider,
                 .missingSubRule, .invalidRule, .invalidRoutes:
                .error
            case .duplicateRule, .shadowedRule, .ignoredRoute:
                .warning
            case .scopedRoutes:
                #if os(macOS)
                .error
                #else
                .info
                #endif
            case .unusedNode, .unusedGroup, .override, .controller, .managedTunnel:
                .info
            }
        }
    }

    @MainActor
    public static func check(
        _ profile: Profile, in store: ProfileStore, settings: RuntimeSettings.Snapshot
    ) async throws -> [Finding] {
        let source = try await store.readCurrentYAML(of: profile)
        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            try inspect(yaml: source, settings: settings)
        }.value
    }

    static func inspect(yaml: String, settings: RuntimeSettings.Snapshot = .defaults) throws -> [Finding] {
        let snapshot = try JSONEncoder().encode(settings)
        let data = try LibmihomoBridge.call { LibmihomoDiagnoseProfile(yaml, snapshot, &$0) }
        return try JSONDecoder().decode([Finding].self, from: data ?? Data())
    }
}
