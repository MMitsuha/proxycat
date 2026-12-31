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

    @Test func deleteSingleEntryRemovesInactiveFileAndPreservesLiveFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let activeURL = dir.appendingPathComponent("proxycat-20260101-120000.log")
        let inactiveURL = dir.appendingPathComponent("proxycat-20260101-120001.log")
        try Data("active\n".utf8).write(to: activeURL)
        try Data("inactive\n".utf8).write(to: inactiveURL)

        let activeEntry = try #require(
            SavedLogFileInfo.parse(url: activeURL, size: 7, modifiedAt: .now, isActive: true)
        )
        let inactiveEntry = try #require(
            SavedLogFileInfo.parse(url: inactiveURL, size: 9, modifiedAt: .now, isActive: false)
        )

        let model = SavedLogsViewModel()
        await model.delete(activeEntry)
        #expect(FileManager.default.fileExists(atPath: activeURL.path))

        await model.delete(inactiveEntry)
        #expect(!FileManager.default.fileExists(atPath: inactiveURL.path))
    }
}
