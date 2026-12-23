import Foundation
import IMessageMaxContract
import MCP
import Synchronization

enum ToolCallDispatch {

    enum InvalidParam { case name, arguments }

    enum Execution {
        case invalidParams(InvalidParam)
        case unknownTool
        case completed(content: [Tool.Content], isError: Bool)
    }

    enum Lane: Sendable {
        case legacyHTTP(session: String)
        case legacyStdio
        case modern(transport: String)

        var logFields: String {
            switch self {
            case .legacyHTTP(let session): "lane=legacy-http session=\(session.prefix(8))"
            case .legacyStdio: "lane=legacy-stdio"
            case .modern(let transport): "lane=modern-\(transport)"
            }
        }

        var acceptsNullArguments: Bool {
            if case .modern = self { false } else { true }
        }
    }

    /// The tools/call requests this process has received from clients other
    /// than the companion. diagnose reports it as `assistant_calls`, and the
    /// companion shows a one-time notice when it first rises above zero.
    static let assistantCalls = Mutex(0)

    /// The tools/call requests running now, on every lane. A helper whose
    /// executable an update replaced waits for this to reach zero before
    /// it stops (`UpdateWatcher`).
    static let callsInFlight = Mutex(0)

    /// The lane of the tools/call running in this task, so a tool can answer
    /// for the connection that asked (diagnose's live_inbox).
    @TaskLocal static var lane: Lane?

    static func execute(_ message: JSONRPCMessage, lane: Lane, catalog: ToolCatalog) async -> Execution {
        guard let name = message.toolName else {
            logCall("unknown", lane, outcome: "invalid_params", elapsed: .zero)
            return .invalidParams(.name)
        }
        guard !message.hasMalformedToolArguments,
            lane.acceptsNullArguments || !(message.params?["arguments"] is NSNull)
        else {
            logCall(name, lane, outcome: "invalid_params", elapsed: .zero)
            return .invalidParams(.arguments)
        }
        return await execute(
            name: name, arguments: message.toolArguments, lane: lane, catalog: catalog,
            fromCompanion: message.clientName == ServiceDefaults.companionClientName)
    }

    /// The whole reply to a legacy tools/call. Its errors are worded as the
    /// SDK's `Server`, which answers every other legacy method, words them.
    static func legacyReply(to message: JSONRPCMessage, lane: Lane, catalog: ToolCatalog) async -> Data {
        let id = message.id ?? NSNull()
        switch await execute(message, lane: lane, catalog: catalog) {
        case .invalidParams(.name):
            return JSONRPC.error(id: id, .invalidParams("Invalid params for tools/call: missing params.name"))
        case .invalidParams(.arguments):
            return JSONRPC.error(id: id, .invalidParams("Invalid params for tools/call: wrong type at params.arguments"))
        case .unknownTool:
            return JSONRPC.error(id: id, .methodNotFound("Unknown tool: \(message.toolName ?? "")"))
        case .completed(let content, let isError):
            return JSONRPC.success(id: id, result: resultJSON(content: content, isError: isError))
        }
    }

    static func execute(
        name: String, arguments: [String: Value]?, lane: Lane, catalog: ToolCatalog, fromCompanion: Bool = false
    ) async -> Execution {
        if !fromCompanion { assistantCalls.withLock { $0 += 1 } }
        callsInFlight.withLock { $0 += 1 }
        defer { callsInFlight.withLock { $0 -= 1 } }
        let start = ContinuousClock.now
        let (execution, outcome) = await $lane.withValue(lane) {
            await run(name, catalog.definition(named: name), arguments: arguments)
        }
        logCall(name, lane, outcome: outcome, elapsed: ContinuousClock.now - start)
        return execution
    }

    private static func logCall(_ name: String, _ lane: Lane, outcome: String, elapsed: Duration) {
        let ms = Double(elapsed.components.seconds) * 1000
            + Double(elapsed.components.attoseconds) / 1e15
        Log.info("call tool=\(Log.sanitizedField(name)) \(lane.logFields) outcome=\(outcome) ms=\(String(format: "%.1f", ms))")
    }

    struct Totals {
        var calls = 0
        var queries = 0
        var opens = 0
        var elapsed: Duration = .zero
    }

    static let totals = Mutex(Totals())

    private static func run(_ name: String, _ definition: ToolDefinition?, arguments: [String: Value]?) async -> (Execution, String) {
        guard let definition else {
            return (.unknownTool, "unknown_tool")
        }

        let scope = Database.CallScope()
        let started = ContinuousClock.now
        defer {
            scope.releaseReader()
            let counts = scope.counts
            totals.withLock {
                $0.calls += 1
                $0.queries += counts.queries
                $0.opens += counts.opens
                $0.elapsed += ContinuousClock.now - started
            }
        }
        do {
            let content = try await Database.$currentCall.withValue(scope) {
                try await withTaskCancellationHandler {
                    if let gate = definition.gate {
                        return try await gate.run { try await definition.handler(arguments) }
                    }
                    return try await definition.handler(arguments)
                } onCancel: {
                    Database.interruptActiveQueries(in: scope)
                }
            }
            return (.completed(content: content, isError: false), "ok")
        } catch {
            let outcome =
                Task.isCancelled || Self.isCancellation(error) ? "cancelled"
                : error is ToolFailure ? "tool_error" : "internal_error"
            return (.completed(content: ToolFailure(error, tool: name).content, isError: true), outcome)
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case DatabaseError.cancelled = error { return true }
        return false
    }

    static func contentJSON(_ content: [Tool.Content]) -> [[String: Any]] {
        content.compactMap { item in
            switch item {
            case .text(let text, nil, nil):
                return ["type": "text", "text": text]
            case .image(let data, let mime, nil, nil):
                return ["type": "image", "data": data.base64EncodedString(), "mimeType": mime]
            default:
                return JSONRPC.jsonValue(encoding: item) as? [String: Any]
            }
        }
    }

    static func structuredContent(from content: [Tool.Content]) -> [String: Any]? {
        guard content.count == 1,
            case .text(let text, _, _) = content[0],
            let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { return nil }
        return object
    }

    static func decodeArguments(_ raw: Any?) -> [String: Value]? {
        guard let raw = raw as? [String: Any] else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: raw),
            let decoded = try? JSONDecoder().decode([String: Value].self, from: data)
        else { return nil }
        return decoded
    }

    static func resultJSON(content: [Tool.Content], isError: Bool) -> [String: Any] {
        var result: [String: Any] = ["content": contentJSON(content)]
        if !isError, let structured = structuredContent(from: content) {
            result["structuredContent"] = structured
        }
        if isError {
            result["isError"] = true
        }
        return result
    }
}
