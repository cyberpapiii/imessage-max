import Foundation
import XCTest
import IMessageMaxContract
import MCP
import Synchronization
@testable import iMessageMax

final class ModernDispatcherTests: XCTestCase {
    private var definitions: [ToolDefinition] = []
    private var catalog: ToolCatalog { ToolCatalog(definitions) }

    func testNativeStatelessServerMatchesDiscoveryAndToolPayloads() async throws {
        registerFakeTool(named: "example") { _ in [.plainText(#"{"ok":true}"#)] }
        let native = Server(info: Version.serverInfo, instructions: Version.instructions,
                            capabilities: Version.serverCapabilities,
                            configuration: .init(protocolVersions: MCP.Version.stateless))
        let tools = catalog.tools
        await native.setHandler(for: ListTools.self) { _, _ in .init(tools: tools) }
        await native.setHandler(for: CallTool.self) { _, _ in
            .init(content: [.plainText(#"{"ok":true}"#)], structuredContent: ["ok": true])
        }
        let (stream, input) = AsyncThrowingStream<Data, Error>.makeStream()
        let output = Mutex<[Data]>([])
        let transport = LegacyLaneTransport(inbound: stream) { reply in output.withLock { $0.append(reply) } }
        try await native.start(transport: transport)
        defer { input.finish() }
        let probes: [(Data, [String])] = [
            (discoverPayload(), ["supportedVersions", "instructions"]),
            (modernRequest(method: "tools/list"), ["tools"]),
            (modernRequest(method: "tools/call", extraParams: ["name": "example", "arguments": [:]]),
             ["content", "structuredContent"])
        ]
        for (request, fields) in probes {
            input.yield(request)
            let received = await eventually { output.withLock { !$0.isEmpty } }
            guard received else { XCTFail("SDK did not answer"); break }
            let data = output.withLock { $0.removeFirst() }
            let raw = try json(data)
            let actual = try XCTUnwrap(raw["result"] as? [String: Any], "\(raw["error"] ?? "missing result")")
            let expected = try result(from: await dispatch(request))
            for key in fields {
                let value = try XCTUnwrap(expected[key] as? NSObject)
                XCTAssertEqual(value, actual[key] as? NSObject, key)
            }
        }
        await native.stop()
    }

    func testMalformedModernEnvelopes() async throws {
        for id: Any in [true, NSNull(), ["invalid"]] {
            var payload = try json(discoverPayload())
            payload["id"] = id
            let reply = await dispatch(try payloadData(payload))
            XCTAssertEqual(try error(from: reply)["code"] as? Int, -32600)
        }
        var payload = try json(discoverPayload())
        var meta = modernMeta()
        meta[ModernMetaKey.clientCapabilities] = "tools"
        payload["params"] = ["_meta": meta]
        let reply = await dispatch(try payloadData(payload))
        XCTAssertEqual(try error(from: reply)["code"] as? Int, -32602)
    }

    func testModernMessageDetection() throws {
        XCTAssertTrue(isModern(try json(discoverPayload())))
        XCTAssertTrue(
            isModern(try json(modernRequest(method: "tools/list")))
        )
        XCTAssertFalse(
            isModern(try json(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#.utf8)))
        )
        XCTAssertFalse(
            isModern(try json(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#.utf8)))
        )
        XCTAssertFalse(
            isModern(try json(Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)))
        )
    }

    func testDiscoverReturnsSupportedVersionsCapabilitiesAndCacheHints() async throws {
        let outcome = await dispatch(discoverPayload())
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 200)
        let result = try result(from: outcome)

        XCTAssertEqual(result["resultType"] as? String, "complete")
        XCTAssertEqual(result["supportedVersions"] as? [String], ["2026-07-28"])
        XCTAssertEqual(result["cacheScope"] as? String, "private")
        XCTAssertNotNil(result["ttlMs"] as? Int)
        XCTAssertNotNil(result["instructions"] as? String)

        let capabilities = try XCTUnwrap(result["capabilities"] as? [String: Any])
        XCTAssertEqual(capabilities.count, 1, "\(capabilities)")
        XCTAssertEqual(capabilities["tools"] as? [String: Bool], ["listChanged": false])

        let meta = try XCTUnwrap(result["_meta"] as? [String: Any])
        let serverInfo = try XCTUnwrap(
            meta["io.modelcontextprotocol/serverInfo"] as? [String: Any]
        )
        XCTAssertEqual(serverInfo["name"] as? String, Version.name)
        XCTAssertEqual(serverInfo["version"] as? String, Version.current)
        XCTAssertEqual(serverInfo["title"] as? String, Version.title)
        XCTAssertNotNil(serverInfo["icons"])
    }

    func testMissingProtocolVersionIsInvalidParams() async throws {
        let payload = try payloadData([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "server/discover",
            "params": ["_meta": ["io.modelcontextprotocol/clientCapabilities": [:]]],
        ])
        let outcome = await dispatch(payload)
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 400)
        let error = try error(from: outcome)
        XCTAssertEqual(error["code"] as? Int, -32602)
    }

    func testMissingClientCapabilitiesIsInvalidParams() async throws {
        let payload = try payloadData([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list",
            "params": ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]],
        ])
        let outcome = await dispatch(payload)
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 400)
        let error = try error(from: outcome)
        XCTAssertEqual(error["code"] as? Int, -32602)
        XCTAssertTrue((error["message"] as? String ?? "").contains("clientCapabilities"))
    }

    func testUnsupportedVersionReturnsSupportedList() async throws {
        let outcome = await dispatch(modernRequest(method: "tools/list", protocolVersion: "2027-01-01"))
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 400)
        let error = try error(from: outcome)
        XCTAssertEqual(error["code"] as? Int, -32022)
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["supported"] as? [String], ["2026-07-28"])
        XCTAssertEqual(data["requested"] as? String, "2027-01-01")
    }

    func testUnknownMethodIsMethodNotFoundWith404() async throws {
        for legacyOnlyMethod in ["ping", "logging/setLevel", "subscriptions/listen", "no/such"] {
            let outcome = await dispatch(modernRequest(method: legacyOnlyMethod))
            XCTAssertEqual(HTTPTransport.status(for: outcome).code, 404, legacyOnlyMethod)
            let error = try error(from: outcome)
            XCTAssertEqual(error["code"] as? Int, -32601, legacyOnlyMethod)
        }
    }

    func testNotificationIsAcceptedWithoutBody() async throws {
        let payload = try payloadData([
            "jsonrpc": "2.0",
            "method": "notifications/cancelled",
            "params": [
                "requestId": 7,
                "_meta": modernMeta(),
            ],
        ])
        let outcome = await dispatch(payload)
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 202)
        XCTAssertNil(outcome.body)
    }

    func testToolsListHasResultTypeCacheHintsAndDeterministicOrder() async throws {
        registerFakeTool(named: "zeta_tool")
        registerFakeTool(named: "alpha_tool")
        registerFakeTool(named: "mid_tool")

        let outcome = await dispatch(modernRequest(method: "tools/list"))
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 200)
        let result = try result(from: outcome)
        XCTAssertEqual(result["resultType"] as? String, "complete")
        XCTAssertEqual(result["cacheScope"] as? String, "private")
        XCTAssertNotNil(result["ttlMs"] as? Int)

        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        XCTAssertEqual(
            tools.map { $0["name"] as? String },
            ["zeta_tool", "alpha_tool", "mid_tool"]
        )
    }

    func testToolCallReturnsCompleteResultWithContentAndStructuredContent() async throws {
        registerFakeTool(named: "modern_echo") { _ in
            [.plainText(#"{"ok":true}"#)]
        }

        let outcome = await dispatch(modernRequest(
                method: "tools/call",
                extraParams: ["name": "modern_echo", "arguments": ["x": 1]]
            ))
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 200)
        let result = try result(from: outcome)
        XCTAssertEqual(result["resultType"] as? String, "complete")
        XCTAssertNil(result["isError"])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "text")
        let structured = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(structured["ok"] as? Bool, true)
        let meta = try XCTUnwrap(result["_meta"] as? [String: Any])
        XCTAssertNotNil(meta["io.modelcontextprotocol/serverInfo"])
    }

    func testToolErrorBecomesIsErrorResultNotProtocolError() async throws {
        registerFakeTool(named: "modern_fail") { _ in
            throw ToolFailure("tool_exploded", "tool exploded")
        }

        let outcome = await dispatch(modernRequest(
                method: "tools/call",
                extraParams: ["name": "modern_fail", "arguments": [:]]
            ))
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 200)
        let result = try result(from: outcome)
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(result["resultType"] as? String, "complete")
    }

    func testUnknownToolIsInvalidParams() async throws {
        let outcome = await dispatch(modernRequest(
                method: "tools/call",
                extraParams: ["name": "does_not_exist", "arguments": [:]]
            ))
        XCTAssertEqual(HTTPTransport.status(for: outcome).code, 400)
        let error = try error(from: outcome)
        XCTAssertEqual(error["code"] as? Int, -32602)
    }

    /// The companion checks status with diagnose, and those checks must not
    /// count as an assistant using the helper.
    func testOnlyCallsFromOtherClientsCountAsAssistantCalls() async throws {
        registerFakeTool(named: "modern_echo")
        let call = ["name": "modern_echo", "arguments": [:]] as [String: Any]
        let before = ToolCallDispatch.assistantCalls.withLock { $0 }
        _ = await dispatch(modernRequest(
            method: "tools/call", client: ServiceDefaults.companionClientName, extraParams: call))
        XCTAssertEqual(ToolCallDispatch.assistantCalls.withLock { $0 }, before)
        _ = await dispatch(modernRequest(method: "tools/call", extraParams: call))
        XCTAssertEqual(ToolCallDispatch.assistantCalls.withLock { $0 }, before + 1)
    }

    func testBase64SentinelDecoding() {
        XCTAssertEqual(HTTPRequestParsing.decodeBase64Sentinel("plain"), "plain")
        let encoded = "=?base64?" + Data("héllo".utf8).base64EncodedString() + "?="
        XCTAssertEqual(HTTPRequestParsing.decodeBase64Sentinel(encoded), "héllo")
        XCTAssertEqual(HTTPRequestParsing.decodeBase64Sentinel("=?base64?!!?="), "=?base64?!!?=")
    }

    func testLogFieldSanitization() {
        XCTAssertEqual(Log.sanitizedField("evil\nname"), "evilname")
        XCTAssertEqual(Log.sanitizedField("tab\there\r\n"), "tabhere")

        let long = String(repeating: "a", count: 300)
        XCTAssertEqual(Log.sanitizedField(long).count, 64)

        XCTAssertEqual(Log.sanitizedField("plug/1.2.3"), "plug/1.2.3")
    }

    func testSerializeFallbackPreservesScalarId() {
        XCTAssertEqual(JSONRPC.fallbackId(for: 7) as? Int, 7)
        XCTAssertEqual(JSONRPC.fallbackId(for: "req-7") as? String, "req-7")
        XCTAssertTrue(JSONRPC.fallbackId(for: nil) is NSNull)
        XCTAssertTrue(JSONRPC.fallbackId(for: ["a": 1]) is NSNull)
    }

    private func registerFakeTool(
        named name: String,
        handler: @escaping @Sendable ([String: Value]?) async throws -> [Tool.Content] = { _ in [.plainText("ok")] }
    ) {
        definitions.append(fakeTool(named: name, handler: handler))
    }

    private func modernMeta(protocolVersion: String = "2026-07-28", client: String = "test-client") -> [String: Any] {
        [
            "io.modelcontextprotocol/protocolVersion": protocolVersion,
            "io.modelcontextprotocol/clientCapabilities": [:],
            "io.modelcontextprotocol/clientInfo": ["name": client, "version": "1.0"],
        ]
    }

    private func modernRequest(
        method: String,
        protocolVersion: String = "2026-07-28",
        client: String = "test-client",
        extraParams: [String: Any] = [:]
    ) -> Data {
        var params = extraParams
        params["_meta"] = modernMeta(protocolVersion: protocolVersion, client: client)
        return (try? payloadData([
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params,
        ])) ?? Data()
    }

    private func discoverPayload() -> Data {
        modernRequest(method: "server/discover")
    }

    private func dispatch(_ data: Data) async -> ModernReply {
        guard case .message(let message) = JSONRPCMessage.parse(data) else {
            XCTFail("payload is not a JSON object")
            return .accepted
        }
        return await ModernDispatcher.handle(message, transport: "test", catalog: catalog)
    }

    private func isModern(_ object: [String: Any]) -> Bool {
        JSONRPCMessage(object).era == .modern
    }

    private func payloadData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func result(from outcome: ModernReply) throws -> [String: Any] {
        let envelope = try json(XCTUnwrap(outcome.body))
        return try XCTUnwrap(envelope["result"] as? [String: Any])
    }

    private func error(from outcome: ModernReply) throws -> [String: Any] {
        let envelope = try json(XCTUnwrap(outcome.body))
        return try XCTUnwrap(envelope["error"] as? [String: Any])
    }
}
