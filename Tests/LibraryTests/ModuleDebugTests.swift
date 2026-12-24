import Foundation
import Testing
@testable import Library

@Suite(.serialized)
struct ModuleDebugTests {
    @Test func debugUsesOnlyTestOverridesAndNeverPublishesChanges() throws {
        var module = MitmModule()
        module.source = """
        parameters:
          - {key: message, default: example}
        mitm:
          domain: [example.com]
          rules:
            - {url: demo, action: local-response, status: 201, new: '{{message}}'}
        """
        module.values = ["message": "saved-value"]
        module.networkHosts = ["example.com"]
        module.allowPolicy = true
        let original = module
        var sample = ModuleDebugSample()
        sample.pattern = "^https://example[.]com/demo$"
        let first = try sample.run(module)
        #expect(first.error.isEmpty)
        #expect(first.patternMatched == true)
        #expect(first.before?.response.body == sample.responseBody)
        #expect(first.after?.response.status == 201)
        #expect(first.after?.response.body == "example")
        #expect(first.matches.first?.action == "local-response")
        sample.values["message"] = "test"
        #expect(try sample.run(module).after?.response.body == "test")
        #expect(module == original)
    }

    @Test func sampleResultDiffAndJSON() throws {
        let module = ModuleDebugSample.exampleModule()
        let result = try ModuleDebugSample().run(module)
        #expect(result.error.isEmpty)
        #expect(result.inScope)
        #expect(result.logs.isEmpty == false)
        let before = try #require(result.before?.response)
        let after = try #require(result.after?.response)
        #expect(after.body != before.body)
        let output = after.rendered(formatJSON: true)
        #expect(output.contains("\n  "))
        let diff = ModuleDebugResult.changes(from: before.rendered(formatJSON: true), to: output)
        #expect(diff.contains("- "))
        #expect(diff.contains("+ "))
        #expect(!diff.contains("Content-Type"))
        #expect(ModuleDebugResult.changes(from: "one\ntwo\nthree", to: "one\nnew\nthree") == "- two\n+ new")
        #expect(ModuleDebugResult.changes(from: "same", to: "same").isEmpty)
    }

    @Test func sensitiveInputsAreNotReturned() throws {
        var sample = ModuleDebugSample()
        sample.requestHeaders = "Authorization: private-test-value"
        let result = try sample.run(.init())
        #expect(!result.error.isEmpty)
        #expect(!result.error.contains("private-test-value"))
        #expect(result.before == nil)
        #expect(result.after == nil)
    }
}
