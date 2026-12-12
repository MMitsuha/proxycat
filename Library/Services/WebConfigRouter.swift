import CryptoKit
import Foundation

/// HTTP routing for the web editor. Kept separate from `WebConfigServer`
/// so socket lifecycle and request handling can evolve independently.
@MainActor
final class WebConfigRouter {
    private let store: ProfileStore
    private let settings: SettingsChangeCoordinator?

    init(store: ProfileStore = .shared, settings: SettingsChangeCoordinator? = nil) {
        self.store = store
        self.settings = settings
    }

    // The browser normalizes line endings in a textarea. Keep the revision tied
    // to the exact bytes read from disk, not to the normalized draft.
    private func revision(name: String, yaml: String) -> String {
        let digest = SHA256.hash(data: Data(name.utf8) + Data([0]) + Data(yaml.utf8))
        return Data(digest).base64EncodedString()
    }

    func respond(to request: WebConfigHTTPRequest, token: String?) async -> WebConfigHTTPResponse {
        if let staticResponse = staticResponse(for: request) {
            return staticResponse
        }

        guard authorized(request, token: token) else {
            return .jsonError("Unauthorized", status: 401)
        }

        if request.path == "/api/default-profile" {
            guard request.method == "GET" else {
                return .empty(status: 405)
            }
            return .json(DefaultProfileResponse(yaml: BundledAssets.defaultProfileYAML ?? ""))
        }

        if request.path == "/api/profiles" {
            switch request.method {
            case "GET":
                return .json(profileSummaries())
            case "POST":
                return await createProfile(request)
            default:
                return .empty(status: 405)
            }
        }

        if request.path.hasPrefix("/api/profiles/") {
            let rest = request.path.dropFirst("/api/profiles/".count)
            let parts = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let id = parts.first, !id.isEmpty else {
                return .jsonError("Missing profile id", status: 400)
            }
            guard let profile = profile(withID: id) else {
                return .jsonError("Profile not found", status: 404)
            }

            if parts.count == 1 {
                switch request.method {
                case "GET":
                    do {
                        let yaml = try await store.readCurrentYAML(of: profile)
                        return .json(ProfileDetail(id: profile.id.uuidString, name: profile.name, yaml: yaml,
                                                   revision: revision(name: profile.name, yaml: yaml)))
                    } catch {
                        return .jsonError(error.localizedDescription, status: Self.status(for: error))
                    }
                case "PUT":
                    return await updateProfile(profile, request: request)
                case "DELETE":
                    do {
                        let yaml = try await store.readCurrentYAML(of: profile)
                        let tag = revision(name: profile.name, yaml: yaml)
                        guard request.headers["if-match"] == "\"\(tag)\"",
                              store.profiles.contains(profile) else { throw ProfileError.contentChanged }
                        try store.delete(profile)
                        return .empty(status: 204)
                    } catch {
                        return .jsonError(error.localizedDescription, status: Self.status(for: error))
                    }
                default:
                    return .empty(status: 405)
                }
            }

            if parts.count == 2, parts[1] == "activate" {
                guard request.method == "POST" else {
                    return .empty(status: 405)
                }
                do {
                    let result: SettingsChangeCoordinator.ApplicationResult
                    if let settings {
                        try store.select(profile)
                        result = await settings.applySelection()
                    } else {
                        try store.setActive(profile)
                        result = .selected
                    }
                    guard store.active == profile else { throw ProfileError.contentChanged }
                    var summary = profileSummary(profile)
                    summary.application = result
                    return .json(summary)
                } catch {
                    return .jsonError(error.localizedDescription, status: Self.status(for: error))
                }
            }
        }

        return .jsonError("Not found", status: 404)
    }

    // MARK: - Static assets

    private func staticResponse(for request: WebConfigHTTPRequest) -> WebConfigHTTPResponse? {
        let path = request.path
        guard path == "/" || path == "/index.html" || path == "/app.css"
            || path == "/app.js" || path == "/favicon.ico"
        else { return nil }

        guard request.method == "GET" else {
            return .empty(status: 405)
        }

        switch path {
        case "/", "/index.html":
            guard let html = BundledAssets.webEditorHTML else {
                return .jsonError("Web editor resource is missing", status: 500)
            }
            return .html(html)
        case "/app.css":
            guard let css = BundledAssets.webEditorCSS else {
                return .jsonError("Web editor stylesheet is missing", status: 500)
            }
            return .css(css)
        case "/app.js":
            guard let js = BundledAssets.webEditorJS else {
                return .jsonError("Web editor script is missing", status: 500)
            }
            return .javascript(js)
        case "/favicon.ico":
            return .empty(status: 204)
        default:
            return nil
        }
    }

    // MARK: - API handlers

    private func createProfile(_ request: WebConfigHTTPRequest) async -> WebConfigHTTPResponse {
        guard let body = try? JSONDecoder().decode(ProfileCreateRequest.self, from: request.body) else {
            return .jsonError("Invalid JSON body", status: 400)
        }
        let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return .jsonError("Profile name cannot be empty", status: 400)
        }
        do {
            let profile = try await store.importYAML(body.yaml, name: name)
            return .json(profileSummary(profile, yaml: body.yaml), status: 201)
        } catch {
            return .jsonError(error.localizedDescription, status: Self.status(for: error))
        }
    }

    private func updateProfile(
        _ profile: Profile,
        request: WebConfigHTTPRequest
    ) async -> WebConfigHTTPResponse {
        guard let body = try? JSONDecoder().decode(ProfileUpdateRequest.self, from: request.body) else {
            return .jsonError("Invalid JSON body", status: 400)
        }
        do {
            let existing = try await store.readCurrentYAML(of: profile)
            guard body.revision == revision(name: profile.name, yaml: existing) else {
                throw ProfileError.contentChanged
            }
            try await store.updateContent(of: profile, yaml: body.yaml, name: body.name, expectedYAML: existing)
            guard let updated = store.profiles.first(where: { $0.id == profile.id }) else {
                throw ProfileError.profileDeleted
            }
            return .json(profileSummary(updated, yaml: body.yaml))
        } catch {
            return .jsonError(error.localizedDescription, status: Self.status(for: error))
        }
    }

    /// Invalid YAML and other caller mistakes are 400s; storage failures
    /// (disk full, index write error) are server errors and must stay
    /// retryable instead of masquerading as a bad request.
    nonisolated static func status(for error: Error) -> Int {
        if error is ProfileValidationError {
            return 400
        }
        if let profileError = error as? ProfileError {
            switch profileError {
            case .profileDeleted:
                return 404
            case .contentChanged, .tunnelRequiresProfile:
                return 409
            default:
                return 400
            }
        }
        return 500
    }

    private func profileSummaries() -> [ProfileSummary] {
        store.profiles.map { profileSummary($0) }
    }

    private func profileSummary(_ profile: Profile, yaml: String? = nil) -> ProfileSummary {
        ProfileSummary(
            id: profile.id.uuidString,
            name: profile.name,
            isActive: profile.id == store.activeProfileID,
            hasRemote: profile.remoteURL != nil,
            revision: yaml.map { revision(name: profile.name, yaml: $0) }
        )
    }

    private func profile(withID id: String) -> Profile? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return store.profiles.first { $0.id == uuid }
    }

    private func authorized(_ request: WebConfigHTTPRequest, token: String?) -> Bool {
        guard let token else { return false }
        if let authorization = request.headers["authorization"],
           authorization.hasPrefix("Bearer ") {
            return Self.secureCompare(String(authorization.dropFirst("Bearer ".count)), token)
        }
        if let queryToken = request.query["token"] {
            return Self.secureCompare(queryToken, token)
        }
        return false
    }

    private static func secureCompare(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

// MARK: - Wire types

private struct ProfileSummary: Encodable {
    let id: String
    let name: String
    let isActive: Bool
    let hasRemote: Bool
    let revision: String?
    var application: SettingsChangeCoordinator.ApplicationResult?
}

private struct ProfileDetail: Codable {
    let id: String
    let name: String
    let yaml: String
    let revision: String
}

private struct DefaultProfileResponse: Codable {
    let yaml: String
}

private struct ProfileCreateRequest: Decodable {
    let name: String
    let yaml: String
}

private struct ProfileUpdateRequest: Decodable {
    let name: String?
    let yaml: String
    let revision: String?
}
