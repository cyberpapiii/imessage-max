import Foundation
import MCP
import Synchronization

actor PendingRequestRegistry {
    struct Key: Hashable {
        let sessionId: String
        let requestId: String
    }

    struct DuplicateRequestId: Error {}

    private struct Entry {
        let generation: UUID
        let continuation: CheckedContinuation<Data, Error>
        let timer: DispatchSourceTimer
    }

    private var entries: [Key: Entry] = [:]
    private let tools = InFlightRequests<Key>()
    private let timeout: Duration

    init(timeout: Duration) {
        self.timeout = timeout
    }

    // A legacy session has one request ID namespace, even though tools run
    // directly and all other requests are forwarded to the SDK. Admission
    // must not suspend between checking both paths and registering a call.
    private func available(_ key: Key) -> Bool {
        entries[key] == nil && !tools.isInFlight(key)
    }

    func runTool<Value: Sendable>(
        _ key: Key, operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        guard available(key) else { return nil }
        let call = tools.start(key, operation)
        return await tools.finish(call)
    }

    func cancelTool(_ key: Key) {
        tools.cancel(key)
    }

    func forward(_ key: Key, route: @escaping @Sendable () async -> Bool) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            guard available(key) else {
                continuation.resume(throwing: DuplicateRequestId())
                return
            }
            let generation = UUID()
            store(key, generation: generation, continuation: continuation)
            Task {
                if await !route() {
                    fail(key, generation: generation, error: MCPError.connectionClosed)
                }
            }
        }
    }

    private func store(_ key: Key, generation: UUID, continuation: CheckedContinuation<Data, Error>) {
        // Use a Dispatch timer instead of Task.sleep here. On this launchd-run
        // service, sleeping unstructured Swift tasks have repeatedly aborted in
        // swift_task_dealloc when they wake around the timeout boundary.
        //
        // Use a cancellable DispatchSourceTimer, not asyncAfter. A cancelled
        // asyncAfter work item stays enqueued (timer source, group, blocks,
        // about 0.65 KiB) until its deadline. Every served request retained
        // its 300 s timer, and sustained load carried tens of MB of dead
        // timers. Cancelling a timer source releases it immediately.
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.setEventHandler { [weak self] in
            Task { [weak self] in
                await self?.fail(key, generation: generation, error: MCPError.serverError(
                    code: .init(rawValue: JSONRPCErrorCode.serverError.rawValue), message: "Request timeout"
                ))
            }
        }
        timer.schedule(deadline: .now() + AsyncTimeout.dispatchInterval(for: timeout))
        timer.resume()
        entries[key] = Entry(generation: generation, continuation: continuation, timer: timer)
    }

    private func take(_ key: Key) -> CheckedContinuation<Data, Error>? {
        let entry = entries.removeValue(forKey: key)
        entry?.timer.cancel()
        return entry?.continuation
    }

    func respond(_ key: Key, data: Data) -> Bool {
        guard let continuation = take(key) else { return false }
        continuation.resume(returning: data)
        return true
    }

    private func fail(_ key: Key, generation: UUID, error: Error) {
        // A queued timeout or route failure can outlive reuse of the same ID.
        guard entries[key]?.generation == generation else { return }
        take(key)?.resume(throwing: error)
    }

    func cleanup(for sessionId: String) {
        for key in entries.keys where key.sessionId == sessionId {
            take(key)?.resume(
                throwing: MCPError.serverError(code: .init(rawValue: JSONRPCErrorCode.serverError.rawValue), message: "Session terminated")
            )
        }
    }

    func removeAll() {
        for key in entries.keys {
            take(key)?.resume(throwing: MCPError.connectionClosed)
        }
    }
}

final class InFlightRequests<Key: Hashable & Sendable>: Sendable {
    struct Call<Value: Sendable>: Sendable {
        let task: Task<Value, Never>
        let trackedKey: Key?
    }

    private let cancellers = Mutex<[Key: @Sendable () -> Void]>([:])

    func start<Value: Sendable>(
        _ key: Key?,
        _ operation: @escaping @Sendable () async -> Value
    ) -> Call<Value> {
        let task = Task { await operation() }
        guard let key else { return Call(task: task, trackedKey: nil) }
        let tracked = cancellers.withLock { entries in
            guard entries[key] == nil else { return false }
            entries[key] = { task.cancel() }
            return true
        }
        return Call(task: task, trackedKey: tracked ? key : nil)
    }

    func isInFlight(_ key: Key) -> Bool {
        cancellers.withLock { $0[key] != nil }
    }

    func finish<Value>(_ call: Call<Value>) async -> Value {
        let value = await withTaskCancellationHandler {
            await call.task.value
        } onCancel: {
            call.task.cancel()
        }
        if let key = call.trackedKey {
            _ = cancellers.withLock { $0.removeValue(forKey: key) }
        }
        return value
    }

    func cancel(_ key: Key) {
        cancellers.withLock { $0[key] }?()
    }
}
