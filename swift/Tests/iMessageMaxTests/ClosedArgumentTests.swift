import MCP
import XCTest
@testable import iMessageMax

final class ClosedArgumentTests: XCTestCase {
    private func error(_ tool: String, _ arguments: [String: Value]) async throws -> (code: String?, message: String) {
        let fixture = try directChatFixture(name: "closed-arguments")
        let body = try await callTool(tool, arguments, database: fixture.database())
        return (body["error"] as? String, body["message"] as? String ?? "")
    }

    func testAnUnknownValueIsAnErrorThatNamesTheChoices() async throws {
        let cases: [(tool: String, arguments: [String: Value], choice: String)] = [
            ("search", ["query": "x", "has": "gif"], "image"),
            ("search", ["query": "x", "sort": "newest"], "recent_first"),
            ("search", ["query": "x", "format": "table"], "grouped_by_chat"),
            ("get_messages", ["chat_id": "chat1", "has": "gif"], "video"),
            ("list_attachments", ["type": "photo"], "image"),
            ("list_attachments", ["sort": "smallest"], "largest_first"),
            ("list_chats", ["sort": "newest"], "most_active"),
            ("get_unread", ["format": "flat"], "summary"),
            ("get_unread", ["format": 3], "summary"),
            ("list_attachments", ["type": "other"], "document"),
            ("list_chats", ["since": 7], "7d"),
        ]
        for (tool, arguments, choice) in cases {
            let error = try await error(tool, arguments)
            XCTAssertEqual(error.code, "validation_error", "\(tool) \(arguments)")
            XCTAssertTrue(error.message.contains(choice), "\(tool): \(error.message)")
        }
    }

    func testAMalformedCursorIsAnErrorNotTheFirstPage() async throws {
        let cases: [(tool: String, arguments: [String: Value])] = [
            ("search", ["query": "x", "cursor": "page2"]),
            ("get_messages", ["chat_id": "chat1", "cursor": "12"]),
            ("get_unread", ["format": "messages", "cursor": "a:b"]),
            ("list_attachments", ["cursor": "1:2:3"]),
            ("list_chats", ["cursor": "page2"]),
            ("list_chats", ["cursor": 5]),
            ("list_chats", ["sort": "recent", "cursor": "3:10:5"]),
            ("list_chats", ["sort": "most_active", "cursor": "10:5"]),
            ("list_chats", ["sort": "alphabetical", "cursor": "10:5"]),
        ]
        for (tool, arguments) in cases {
            let error = try await error(tool, arguments)
            XCTAssertEqual(error.code, "invalid_cursor", "\(tool) \(arguments)")
        }
    }

    func testEveryValueASchemaListsIsAccepted() async throws {
        let fixture = try directChatFixture(name: "schema-choices")
        let catalog = ToolCatalog(database: fixture.database(), resolver: makeSeededResolver(), access: makeTestMessagesAccess())
        for name in ["search", "get_messages", "get_unread", "list_attachments", "list_chats"] {
            let definition = try XCTUnwrap(catalog.definition(named: name))
            let properties = try XCTUnwrap(definition.tool.inputSchema.objectValue?["properties"]?.objectValue)
            for (argument, schema) in properties {
                for choice in schema.objectValue?["enum"]?.arrayValue ?? [] {
                    let body = try await callTool(
                        name, ["query": "x", "chat_id": "chat1", argument: choice].filter { properties[$0.key] != nil },
                        database: fixture.database())
                    XCTAssertNil(body["error"], "\(name) \(argument)=\(choice)")
                }
            }
        }
    }

    func testGetMessagesListsVideosAmongItsContentFilters() async throws {
        let definition = GetMessagesTool.definition(db: Database(), resolver: makeSeededResolver())
        let has = definition.tool.inputSchema.objectValue?["properties"]?.objectValue?["has"]?.objectValue
        XCTAssertEqual(has?["enum"]?.arrayValue?.compactMap(\.stringValue), ["links", "attachments", "images", "videos"])
    }
}
