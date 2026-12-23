import Foundation
import MCP
import Synchronization

enum ToolCallDispatch {

    enum Execution {
        case unknownTool
        case completed(content: [Tool.Content], isError: Bool)
    }

    static func unknownToolError(_ name: String) -> MCPError {
        .methodNotFound("Unknown tool: \(name)")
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
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000
            + Double(elapsed.components.attoseconds) / 1e15
        let line = "call tool=\(Log.sanitizedField(name)) \(lane.logFields) outcome=\(outcome) ms=\(String(format: "%.1f", ms))"
        Log.info(line)
        return execution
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
