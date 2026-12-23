// Every reply goes through one writer task. The SDK's StdioTransport is an
// actor whose `send` suspends when stdout is full, and a second `send` would
// otherwise run in that gap and splice its bytes into the first line.
import Foundation
import MCP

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

    init(base: any Transport, catalog: ToolCatalog) {
        let (inbound, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.base = base
        self.catalog = catalog
        self.continuation = continuation
        let (outgoing, outgoingContinuation) = AsyncStream<Data>.makeStream()
        self.outgoing = outgoing
        self.outgoingContinuation = outgoingContinuation
        self.legacy = LegacyLaneTransport(inbound: inbound) { data in
            outgoingContinuation.yield(data)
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
            await withDiscardingTaskGroup { group in
                do {
                    for try await data in upstream {
                        let message: JSONRPCMessage? =
                            if case .message(let message) = JSONRPCMessage.parse(data) { message } else { nil }
                        if let cancelled = message?.cancelledRequestKey {
                            inFlight.cancel(cancelled)
                        }
                        guard let message, message.era == .modern else {
                            EraLog.legacy(
                                message,
                                transport: "stdio",
                                version: message?.params?["protocolVersion"] as? String ?? "legacy"
                            )
                            if let message, message.kind == .request, let key = message.requestKey {
                                if inFlight.isInFlight(key) {
                                    outgoingContinuation.yield(JSONRPC.idInUse(message.id))
                                    continue
                                }
                                if message.method == "tools/call" {
                                    let call = inFlight.start(key) {
                                        await ToolCallDispatch.legacyReply(to: message, lane: .legacyStdio, catalog: catalog)
                                    }
                                    group.addTask {
                                        let reply = await inFlight.finish(call)
                                        // The protocol wants no reply to a call its client
                                        // cancelled. One the end-of-input bound cut off gets one.
                                        let withdrawn = call.task.isCancelled && !Task.isCancelled
                                        if !withdrawn { outgoingContinuation.yield(reply) }
                                    }
                                    continue
                                }
                            }
                            continuation.yield(message?.legacyPayload(data) ?? data)
                            continue
                        }
                        let call = inFlight.start(message.kind == .request ? message.requestKey : nil) {
                            await ModernDispatcher.handle(message, transport: "stdio", catalog: catalog)
                        }
                        group.addTask {
                            if let response = await inFlight.finish(call).body {
                                outgoingContinuation.yield(response)
                            }
                        }
                    }
                    // The bridge has disconnected. Stop the SDK before EOF
                    // to avoid its sleeping error-reply drain on launchd.
                    if base is SocketTransport { await server?.stop() }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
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
