import Foundation
import MCP

/// The server's icons in each era's handshake.
extension IconMetadata {
    private static let serverInfoMarker = Data(#""serverInfo""#.utf8)

    nonisolated(unsafe) static let serverIconsJSON: [[String: Any]] =
        JSONRPC.jsonValue(encoding: icons) as? [[String: Any]] ?? []

    /// Adds `serverInfo.icons` to the SDK's `initialize` result. Only
    /// revisions from `LegacyProtocol.serverIconsSince` on define the field, and
    /// the SDK's `Server` sends one `Implementation` to every revision.
    static func injectServerIcons(into data: Data) -> Data {
        guard data.contains(serverInfoMarker),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var result = object["result"] as? [String: Any],
              let version = result["protocolVersion"] as? String,
              LegacyProtocol.definesServerIcons(version),
              var serverInfo = result["serverInfo"] as? [String: Any],
              serverInfo["icons"] == nil else {
            return data
        }

        serverInfo["icons"] = serverIconsJSON
        result["serverInfo"] = serverInfo
        object["result"] = result

        return (try? JSONSerialization.data(withJSONObject: object)) ?? data
    }
}
