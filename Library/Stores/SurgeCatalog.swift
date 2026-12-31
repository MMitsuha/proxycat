import Foundation

/// Shared bounds and native policy review for the host and the packet extension.
enum SurgeCatalog {
    private static let maximumBytes = 8 * 1024 * 1024

    static func load(_ file: URL) throws -> [SurgeModule] {
        let data: Data
        do {
            let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard type == .typeRegular else { throw ModuleStoreError.unreadable }
            data = try SurgeModule.read(file, limit: maximumBytes)
        } catch where error.isFileNotFound {
            return []
        }
        let modules = try JSONDecoder().decode([SurgeModule].self, from: data)
        try validate(modules)
        return modules
    }

    private static func validate(_ modules: [SurgeModule]) throws {
        guard modules.count <= 128 else { throw ModuleStoreError.tooLarge }
        var ids = Set<UUID>()
        var origins = [UUID?: Set<URL>]()
        for module in modules {
            guard ids.insert(module.id).inserted else { throw ModuleStoreError.unreadable }
            guard module.source.utf8.count <= SurgeModule.maximumSourceBytes else { throw ModuleStoreError.tooLarge }
            guard !module.url.isEmpty else { continue }
            let url = try ModuleResourceFetcher.checkedURL(module.url)
            guard module.updatedAt != nil else { throw ModuleStoreError.changed }
            guard origins[module.profileID, default: []].insert(url).inserted else { throw ModuleStoreError.changed }
        }
    }

    static func encode(_ modules: [SurgeModule]) throws -> Data {
        try validate(modules)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(modules)
        guard data.count <= maximumBytes else { throw ModuleStoreError.tooLarge }
        return data
    }

    static func review(_ data: Data, profileID: UUID?, yaml: String? = nil) throws -> SurgeReview {
        var args: [String: Any] = ["catalog": try JSONSerialization.jsonObject(with: data)]
        if let profileID { args["profileID"] = profileID.uuidString }
        if let yaml { args["yaml"] = yaml }
        return try CoreBridge.call("surge.review", args)
    }
}
