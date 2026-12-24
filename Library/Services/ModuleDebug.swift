import Foundation
import Libmihomo

/// Ephemeral test data. Never initialized from a captured exchange or a
/// module's installed parameter values, permissions or storage namespace.
public struct ModuleDebugSample: Equatable, Sendable {
    public var url = "https://example.com/demo"
    public var method = "GET"
    public var pattern = ""
    public var status = "200"
    public var requestHeaders = "Accept: application/json"
    public var requestBody = ""
    public var responseHeaders = "Content-Type: application/json"
    public var responseBody = #"{"message":"hello","count":1}"#
    public var values: [String: String] = [:]

    public init() {}

    public static func exampleModule() -> MitmModule {
        var module = MitmModule()
        module.source = """
        mitm:
          domain: [example.com]
          rules:
            - url: '^https://example[.]com/demo$'
              action: request-header
              header: X-Sample
              operation: set
              new: demo
            - url: '/demo$'
              action: response-js
              script: |
                function rewrite(message) {
                  const data = JSON.parse(message.body)
                  console.log("count", data.count)
                  data.count += 1
                  message.body = JSON.stringify(data)
                  return message
                }
        """
        return module
    }

    public func run(_ module: MitmModule) throws -> ModuleDebugResult {
        struct Input: Encodable {
            struct Source: Encodable {
                let source, url: String
                let values, scripts: [String: String]
                let files: [String: Data]
            }
            struct Sample: Encodable {
                let url, method, pattern: String
                let status: Int
                let requestHeaders, requestBody, responseHeaders, responseBody: String
            }
            let module: Source
            let sample: Sample
        }

        guard module.source.utf8.count <= MitmModule.maximumSourceBytes else { throw ModuleStoreError.tooLarge }
        // Preserve only the base for resolving relative resource references.
        // In particular, a remote subscription query is never a debug input.
        var base = URLComponents(string: module.url)
        base?.user = nil
        base?.password = nil
        base?.query = nil
        base?.fragment = nil
        let input = Input(
            module: .init(source: module.source, url: base?.string ?? "", values: values,
                          scripts: module.scripts, files: module.files),
            sample: .init(url: url, method: method, pattern: pattern, status: Int(status) ?? 0,
                          requestHeaders: requestHeaders, requestBody: requestBody,
                          responseHeaders: responseHeaders, responseBody: responseBody)
        )
        let data = try JSONEncoder().encode(input)
        guard data.count <= 9 * 1024 * 1024 else { throw ModuleStoreError.tooLarge }
        let result = LibmihomoDebugModule(String(decoding: data, as: UTF8.self))
        return try JSONDecoder().decode(ModuleDebugResult.self, from: Data(result.utf8))
    }
}

public struct ModuleDebugResult: Decodable, Sendable {
    public struct Message: Decodable, Sendable {
        public let url, method: String?
        public let status: Int?
        public let headers: [String: [String]]
        public let body: String

        public func rendered(formatJSON: Bool) -> String {
            var lines: [String] = []
            if let method, let url { lines.append("\(method) \(url)") }
            if let status { lines.append("HTTP \(status)") }
            for key in headers.keys.sorted() {
                for value in headers[key] ?? [] { lines.append("\(key): \(value)") }
            }
            if !body.isEmpty {
                lines.append("")
                lines.append(formatJSON ? formattedJSON ?? body : body)
            }
            return lines.joined(separator: "\n")
        }

        private var formattedJSON: String? {
            guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8)),
                  let data = try? JSONSerialization.data(withJSONObject: object,
                                                         options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                  data.count <= 512 * 1024 else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    public struct Exchange: Decodable, Sendable {
        public let request, response: Message
    }

    public struct Match: Decodable, Sendable {
        public let index: Int
        public let phase, action, pattern: String
        public let changed: Bool
        public let elapsedMS: Double
    }

    public let before, after: Exchange?
    public let patternMatched: Bool?
    public let inScope, localReply: Bool
    public let checked, conditionsMissed: Int
    public let matches: [Match]
    public let logs, warnings: [String]
    public let elapsedMS: Double
    public let error: String

    /// A compact line diff. Trim the shared edges first and cap the quadratic
    /// comparison for generated documents with thousands of changed lines.
    public static func changes(from before: String, to after: String) -> String {
        guard before != after else { return "" }
        var old = before.components(separatedBy: "\n")[...]
        var new = after.components(separatedBy: "\n")[...]
        while let line = old.first, line == new.first {
            old.removeFirst()
            new.removeFirst()
        }
        while let line = old.last, line == new.last {
            old.removeLast()
            new.removeLast()
        }
        if old.count + new.count > 512 {
            return (old.map { "- " + $0 } + new.map { "+ " + $0 }).joined(separator: "\n")
        }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var i = 0, j = 0, lines: [String] = []
        while i < old.count || j < new.count {
            if removed.contains(i) {
                lines.append("- " + old[old.startIndex + i])
                i += 1
            } else if inserted.contains(j) {
                lines.append("+ " + new[new.startIndex + j])
                j += 1
            } else {
                i += 1
                j += 1
            }
        }
        return lines.joined(separator: "\n")
    }
}
