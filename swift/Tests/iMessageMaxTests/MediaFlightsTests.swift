import MCP
import Synchronization
import XCTest
@testable import iMessageMax

final class MediaFlightsTests: XCTestCase {
    func testOverlappingRendersShareWorkButDoNotCacheOrShareCancellation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = AttachmentFile(rowId: 1, path: url.path, type: .image, uti: nil,
                                  mimeType: "image/png", totalBytes: 1, displayName: "test")
        let key = try XCTUnwrap(MediaFlights.Key(file, .vision, TextRequest()))
        XCTAssertNotEqual(key, MediaFlights.Key(file, .thumb, TextRequest()))
        let flights = MediaFlights()
        let operations = Mutex(0)
        let (events, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let render: @Sendable () async throws -> TypedAttachmentContent = {
            operations.withLock { $0 += 1 }
            for await _ in events { break }
            try Task.checkCancellation()
            return TypedAttachmentContent(blocks: [.plainText("rendered")])
        }
        let a = Task { try await flights.render(key, operation: render) }
        let b = Task { try await flights.render(key, operation: render) }
        let deadline = ContinuousClock.now + .seconds(5)
        while await flights.waiters < 2 && ContinuousClock.now < deadline { await Task.yield() }
        let active = await flights.waiters
        XCTAssertEqual(active, 2)
        a.cancel()
        release.finish()
        do { _ = try await a.value; XCTFail("cancelled request returned") } catch is CancellationError {}
        let result = try await b.value
        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(operations.withLock { $0 }, 1)
        _ = try await flights.render(key, operation: render)
        XCTAssertEqual(operations.withLock { $0 }, 2)
        try Data([1, 2]).write(to: url)
        XCTAssertNotEqual(key, MediaFlights.Key(file, .vision, TextRequest()))
    }
}
