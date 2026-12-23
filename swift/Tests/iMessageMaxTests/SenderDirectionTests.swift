import MCP
import XCTest
@testable import iMessageMax

/// Messages can store the other person's handle on a message I sent in a
/// 1:1 chat, so a handle does not say who wrote it.
final class SenderDirectionTests: XCTestCase {
    func testFromAPersonNeverReturnsMyMessagesToThem() async throws {
        let fixture = try ToolTestDatabase(name: "sender-direction")
        try fixture.insertHandle(rowId: 1, handle: "+15550000002")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;+15550000002")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        for (row, mine) in [(1, false), (2, true)] {
            try fixture.insertMessage(
                rowId: row, guid: "g\(row)", text: "volcano HTTPS://example.com/\(row)", date: Int64(row) * 1_000,
                isFromMe: mine, handleId: 1)
            try fixture.joinChatMessage(chatId: 1, messageId: row)
        }
        let calls: [(tool: String, arguments: [String: Value], list: String)] = [
            ("search", ["query": "volcano"], "results"),
            ("get_messages", ["chat_id": "chat1"], "messages"),
        ]
        for person in ["Bob", "+15550000002", "5550000"] {
            for (tool, arguments, list) in calls {
                let reply = try await callTool(
                    tool, arguments.merging(["from_person": .string(person)]) { $1 },
                    database: fixture.database(), resolver: makeSeededResolver())
                let messages = try decodeJSONArray(try XCTUnwrap(reply[list], "\(tool): \(reply)"))
                XCTAssertEqual(messages.compactMap { $0["id"] as? String }, ["msg_1"], "\(tool) from \(person)")
                if tool == "get_messages" {
                    XCTAssertEqual(messages.first?["links"] as? [String], ["HTTPS://example.com/1"])
                }
            }
        }
    }
}
