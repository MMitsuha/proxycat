import Foundation
import Testing
@testable import ApplicationLibrary
import Library

@Suite @MainActor struct SavedLogFileViewModelTests {
    @Test func oversizedRefreshReplacesPreviousDocumentWithExportMessage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("first line\n".utf8).write(to: url)
        let model = SavedLogFileViewModel()
        await model.load(path: url.path)
        #expect(model.document?.lines.map(\.text) == ["first line"])

        let size = SavedLogFileReader.maxViewableBytes + 1
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
        await model.load(path: url.path, force: true)

        #expect(model.document == nil)
        #expect(model.loadError == SavedLogFileReadError.fileTooLarge(size).localizedDescription)
        #expect(!model.loadErrorIsRetryable)
        #expect(!model.isLoading)
    }
}
