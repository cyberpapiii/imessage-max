// Every reply goes through one writer task. The SDK's StdioTransport is an
// actor whose `send` suspends when stdout is full, and a second `send` would
// otherwise run in that gap and splice its bytes into the first line.
import Foundation
import MCP
import Synchronization

actor DualEraStdio {
    /// How long calls still running when input ends may take. It exceeds
    /// what any tool allows itself (`wait_for_messages`, a send's script
    /// timeout), so it cuts off only a call that hangs.
    static let endOfInputBound: Duration = .seconds(60)

    nonisolated let legacy: LegacyLaneTransport

    private let base: any Transport
    private let catalog: ToolCatalog
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let outgoing: AsyncStream<Data>
    private let outgoingContinuation: AsyncStream<Data>.Continuation
    private var readLoop: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private let inFlight = InFlightRequests<String>()
    private let forwarded = ForwardedRequests()

    init(base: any Transport, catalog: ToolCatalog) {
        let (inbound, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.base = base
        self.catalog = catalog
        self.continuation = continuation
        let (outgoing, outgoingContinuation) = AsyncStream<Data>.makeStream()
        self.outgoing = outgoing
        self.outgoingContinuation = outgoingContinuation
        self.legacy = LegacyLaneTransport(inbound: inbound) { [forwarded] data in
            outgoingContinuation.yield(data)
            forwarded.replied(with: data)
        }
    }

    func start(server: Server? = nil) async throws {
        try await base.connect()
        try await server?.start(transport: legacy)
        let upstream = await base.receive()
        let base = self.base
        let catalog = self.catalog
        let continuation = self.continuation
        let outgoing = self.outgoing
        let outgoingContinuation = self.outgoingContinuation
        let inFlight = self.inFlight
        let forwarded = self.forwarded
        writer = Task {
            for await data in outgoing {
                do {
                    try await base.send(data)
                } catch {
                    Log.error("stdio write failed; response dropped: \(error)")
                }
            }
        }
        readLoop = Task {
            let ended: Result<Void, any Error> = await withDiscardingTaskGroup { group in
                do {
                    for try await data in upstream {
                        let message: JSONRPCMessage? =
                            if case .message(let message) = JSONRPCMessage.parse(data) { message } else { nil }
                        if let cancelled = message?.cancelledRequestKey {
                            inFlight.cancel(cancelled)
                        }
                        let key = message?.kind == .request ? message?.requestKey : nil
                        if let key, inFlight.isInFlight(key) {
                            outgoingContinuation.yield(JSONRPC.idInUse(message?.id))
                            continue
                        }
                        func run(_ operation: @escaping @Sendable () async -> Data?) {
                            let call = inFlight.start(key, operation)
                            group.addTask {
                                let reply = await inFlight.finish(call)
                                // The protocol wants no reply to a request its client
                                // cancelled. One the end-of-input bound cut off gets one.
                                let withdrawn = call.task.isCancelled && !Task.isCancelled
                                if let reply, !withdrawn { outgoingContinuation.yield(reply) }
                            }
                        }
                        if let message, message.era == .modern {
                            run { await ModernDispatcher.handle(message, transport: "stdio", catalog: catalog).body }
                            continue
                        }
                        EraLog.legacy(
                            message,
                            transport: "stdio",
                            version: message?.params?["protocolVersion"] as? String ?? "legacy"
                        )
                        if let message, key != nil, message.method == "tools/call" {
                            run { await ToolCallDispatch.legacyReply(to: message, lane: .legacyStdio, catalog: catalog) }
                            continue
                        }
                        if let key, server != nil {
                            let replied = forwarded.expect(key)
                            run {
                                for await _ in replied {}
                                return nil
                            }
                        }
                        continuation.yield(message?.legacyPayload(data) ?? data)
                    }
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
            // The SDK drops the replies it still owes when its input ends, so
            // that waits until the group has seen every reply.
            switch ended {
            case .success:
                // The bridge has disconnected. Stop the SDK before EOF
                // to avoid its sleeping error-reply drain on launchd.
                if base is SocketTransport { await server?.stop() }
                continuation.finish()
            case .failure(let error):
                continuation.finish(throwing: error)
            }
        }
    }

    /// Call once input has ended. Every call still running gets its reply
    /// written; past `bound` they are cancelled first.
    func drain(within bound: Duration = endOfInputBound) async {
        let deadline = DispatchDeadline.arm(bound) { [readLoop] in readLoop?.cancel() }
        await readLoop?.value
        deadline.cancel()
        outgoingContinuation.finish()
        await writer?.value
        await base.disconnect()
    }

    func stop() async {
        readLoop?.cancel()
        outgoingContinuation.finish()
        await writer?.value
        await base.disconnect()
        continuation.finish()
    }
}

/// The requests the SDK's `Server` is answering.
private final class ForwardedRequests: Sendable {
    private let waiting = Mutex<[String: AsyncStream<Never>.Continuation]>([:])

    /// The stream ends when the reply has been written.
    func expect(_ key: String) -> AsyncStream<Never> {
        let (replied, continuation) = AsyncStream<Never>.makeStream()
        waiting.withLock { $0[key] = continuation }
        return replied
    }

    func replied(with data: Data) {
        guard case .message(let message) = JSONRPCMessage.parse(data), message.kind == .response,
              let key = message.requestKey else { return }
        waiting.withLock { $0.removeValue(forKey: key) }?.finish()
    }
}
