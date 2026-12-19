import XCTest
import MCP
@testable import iMessageMax

final class PendingRequestRegistryTests: XCTestCase {

    private func startRequest(
        _ registry: PendingRequestRegistry,
        sessionId: String,
        id: String
    ) async -> Task<Data, Error> {
        let routed = expectation(description: "SDK received request")
        let task = Task {
            try await registry.forward(.init(sessionId: sessionId, requestId: id)) {
                routed.fulfill()
                return true
            }
        }
        await fulfillment(of: [routed], timeout: 2)
        return task
    }

    func testResponseReachesWaiterOnlyOnce() async throws {
        let registry = PendingRequestRegistry(timeout: .seconds(30))
        let expected = Data("ok".utf8)
        let key = PendingRequestRegistry.Key(sessionId: "s1", requestId: "1")
        let waiter = await startRequest(registry, sessionId: key.sessionId, id: key.requestId)
        let delivered = await registry.respond(key, data: expected)
        let duplicate = await registry.respond(key, data: expected)
        XCTAssertTrue(delivered)
        XCTAssertFalse(duplicate)
        let value = try await waiter.value
        XCTAssertEqual(value, expected)
    }

    func testForwardedRequestBlocksDuplicateRoutingAndToolExecution() async throws {
        let registry = PendingRequestRegistry(timeout: .seconds(30))
        let key = PendingRequestRegistry.Key(sessionId: "s1", requestId: "1")
        let first = await startRequest(registry, sessionId: key.sessionId, id: key.requestId)
        do {
            _ = try await registry.forward(key) {
                XCTFail("duplicate request reached the SDK")
                return false
            }
            XCTFail("duplicate request accepted")
        } catch is PendingRequestRegistry.DuplicateRequestId {}
        let duplicate = await registry.runTool(key) {
            XCTFail("duplicate tool executed")
            return true
        }
        XCTAssertNil(duplicate)
        _ = await registry.respond(key, data: Data())
        _ = try await first.value
    }

    func testToolReservesIdUntilFinished() async throws {
        let registry = PendingRequestRegistry(timeout: .seconds(30))
        let key = PendingRequestRegistry.Key(sessionId: "s1", requestId: "1")
        let result = await registry.runTool(key) {
            do {
                _ = try await registry.forward(key) {
                    XCTFail("duplicate request reached the SDK")
                    return false
                }
                XCTFail("duplicate request accepted")
            } catch is PendingRequestRegistry.DuplicateRequestId {
            } catch {
                XCTFail("unexpected error: \(error)")
            }
            return true
        }
        XCTAssertEqual(result, true)
        let reused = await startRequest(registry, sessionId: key.sessionId, id: key.requestId)
        _ = await registry.respond(key, data: Data())
        _ = try await reused.value
    }

    func testTimeoutResumesWithRequestTimeoutError() async throws {
        let registry = PendingRequestRegistry(timeout: .milliseconds(50))

        do {
            _ = try await registry.forward(.init(sessionId: "s1", requestId: "1")) { true }
            XCTFail("expected timeout")
        } catch let error as MCPError {
            guard case .serverError(let code, let message, _) = error else {
                return XCTFail("expected serverError, got \(error)")
            }
            XCTAssertEqual(code, -32000)
            XCTAssertEqual(message, "Request timeout")
        }

        let delivered = await registry.respond(.init(sessionId: "s1", requestId: "1"), data: Data())
        XCTAssertFalse(delivered)
    }

    func testCleanupForSessionOnlyTouchesThatSession() async throws {
        let registry = PendingRequestRegistry(timeout: .seconds(30))

        let s1 = await startRequest(registry, sessionId: "s1", id: "1")
        let s2 = await startRequest(registry, sessionId: "s2", id: "1")

        await registry.cleanup(for: "s1")

        do {
            _ = try await s1.value
            XCTFail("s1 should be terminated")
        } catch let error as MCPError {
            guard case .serverError(let code, let message, _) = error else {
                return XCTFail("expected serverError, got \(error)")
            }
            XCTAssertEqual(code, -32000)
            XCTAssertEqual(message, "Session terminated")
        }

        let delivered = await registry.respond(.init(sessionId: "s2", requestId: "1"), data: Data("s2".utf8))
        XCTAssertTrue(delivered)
        let value = try await s2.value
        XCTAssertEqual(value, Data("s2".utf8))
    }

    func testRemoveAllResumesEverythingWithConnectionClosed() async throws {
        let registry = PendingRequestRegistry(timeout: .seconds(30))

        let a = await startRequest(registry, sessionId: "s1", id: "1")
        let b = await startRequest(registry, sessionId: "s2", id: "2")

        await registry.removeAll()

        for task in [a, b] {
            do {
                _ = try await task.value
                XCTFail("expected connectionClosed")
            } catch let error as MCPError {
                guard case .connectionClosed = error else {
                    return XCTFail("expected connectionClosed, got \(error)")
                }
            }
        }

        let delivered = await registry.respond(.init(sessionId: "s1", requestId: "1"), data: Data())
        XCTAssertFalse(delivered)
    }
}
