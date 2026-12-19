// Keep per-request dispatch independent of the SDK handshake server.
// The two lanes share a listener, and Plug sends modern headers on legacy requests.
import Foundation
import IMessageMaxContract
import MCP

enum ModernReply {
    case accepted
    case result(Data)
    case error(Data, JSONRPCErrorCode)

    var body: Data? {
        switch self {
        case .accepted: nil
        case .result(let data), .error(let data, _): data
        }
    }
}

enum ModernDispatcher {
    private static let catalogTTLMs = 3_600_000
    private static let catalogCacheScope = "private"

    static func handle(_ message: JSONRPCMessage, transport: String, catalog: ToolCatalog) async -> ModernReply {
        guard let id = message.id, let method = message.method else {
            return .accepted
        }

        guard message.version == "2.0", id is String || (id is NSNumber && CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID()) else {
            return error(NSNull(), .invalidRequest, "Expected JSON-RPC 2.0 and a string or numeric id")
        }
        let meta = message.meta ?? [:]

        guard let requestedVersion = meta[ModernMetaKey.protocolVersion] as? String else {
            return error(id, .invalidParams, "Missing required _meta field \(ModernMetaKey.protocolVersion)")
        }

        guard ModernProtocol.supported.contains(requestedVersion) else {
            return error(
                id,
                .unsupportedProtocolVersion,
                "Unsupported protocol version",
                data: ["supported": ModernProtocol.supported, "requested": requestedVersion]
            )
        }

        guard meta[ModernMetaKey.clientCapabilities] is [String: Any] else {
            return error(id, .invalidParams, "Missing required _meta field \(ModernMetaKey.clientCapabilities)")
        }

        if meta[ModernMetaKey.clientInfo] != nil,
           message.clientName == nil || message.clientInfo?["version"] as? String == nil {
            return error(id, .invalidParams, "clientInfo needs a name and version")
        }
        EraLog.modern(message, transport: transport, version: requestedVersion)

        switch method {
        case "server/discover":
            return success(id, discoverResult())
        case "tools/list":
            return success(id, toolsListResult(catalog))
        case "tools/call":
            return await callTool(id: id, message: message, transport: transport, catalog: catalog)
        default:
            return error(id, .methodNotFound, "Method not found: \(method)")
        }
    }

    private static func discoverResult() -> [String: Any] {
        var serverInfo = Version.serverInfoJSON
        if !IconMetadata.serverIconsJSON.isEmpty {
            serverInfo["icons"] = IconMetadata.serverIconsJSON
        }
        return [
            "resultType": "complete",
            "supportedVersions": ModernProtocol.supported,
            "capabilities": Version.capabilitiesJSON,
            "instructions": Version.instructions,
            "ttlMs": catalogTTLMs,
            "cacheScope": catalogCacheScope,
            "_meta": [ModernMetaKey.serverInfo: serverInfo],
        ]
    }

    private static func toolsListResult(_ catalog: ToolCatalog) -> [String: Any] {
        var result = completeResult()
        result["tools"] = catalog.toolsJSON
        result["ttlMs"] = catalogTTLMs
        result["cacheScope"] = catalogCacheScope
        return result
    }

    private static func callTool(id: Any, message: JSONRPCMessage, transport: String, catalog: ToolCatalog) async -> ModernReply {
        guard let name = message.toolName else {
            return error(id, .invalidParams, "Missing required parameter: name")
        }
        guard !message.hasMalformedToolArguments, !(message.params?["arguments"] is NSNull) else {
            return error(id, .invalidParams, "Invalid parameter: arguments must be an object")
        }

        switch await ToolCallDispatch.execute(
            name: name, arguments: message.toolArguments, lane: .modern(transport: transport), catalog: catalog,
            fromCompanion: message.clientName == ServiceDefaults.companionClientName
        ) {
        case .unknownTool:
            return error(id, .invalidParams, "Unknown tool: \(name)")
        case .completed(let content, let isError):
            var result = completeResult()
            result.merge(ToolCallDispatch.resultJSON(content: content, isError: isError)) { _, new in new }
            return success(id, result)
        }
    }

    private static func completeResult() -> [String: Any] {
        [
            "resultType": "complete",
            "_meta": [ModernMetaKey.serverInfo: Version.serverInfoJSON],
        ]
    }

    private static func success(_ id: Any, _ result: [String: Any]) -> ModernReply {
        do {
            return .result(try JSONRPC.success(id: id, result: result))
        } catch {
            Log.error("modern serialize failed: \(error)")
            return .result(
                JSONRPC.error(
                    id: JSONRPC.fallbackId(for: id),
                    code: .internalError,
                    message: "Internal error: response serialization failed"
                )
            )
        }
    }

    private static func error(
        _ id: Any,
        _ code: JSONRPCErrorCode,
        _ message: String,
        data: [String: Any]? = nil
    ) -> ModernReply {
        .error(JSONRPC.error(id: id, code: code, message: message, data: data), code)
    }
}
