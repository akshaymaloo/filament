import XCTest

@MainActor
final class DocumentModelTests: XCTestCase {
    func testResetDuringLoadKeepsModelEmpty() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).obj")
        try Data("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let model = DocumentModel()
        model.load(url: url)
        XCTAssertTrue(model.isLoading)
        model.reset()
        XCTAssertFalse(model.isLoading)

        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(model.document)
        XCTAssertNil(model.fileURL)
        XCTAssertFalse(model.isLoading)
    }

    func testLoadStillPublishesWithoutReset() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).obj")
        try Data("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let model = DocumentModel()
        model.load(url: url)
        for _ in 0..<50 where model.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(model.document)
    }
}
