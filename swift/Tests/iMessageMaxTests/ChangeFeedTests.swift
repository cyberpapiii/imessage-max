import MCP
import XCTest
@testable import iMessageMax

final class ChangeFeedTests: XCTestCase {
    func testChangesAreReplayableAndCarryNoBodies() async throws {
        let fixture = try directChatFixture(name: "change-feed")
        try fixture.execute("ALTER TABLE message ADD COLUMN is_delivered INTEGER DEFAULT 0")
        try fixture.insertMessage(rowId: 1, guid: "one", text: "private", date: 42, isFromMe: true)
        try fixture.joinChatMessage(chatId: 1, messageId: 1)
        let feed = ChangeFeed(db: fixture.database())
        let initial = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1"]))
        let cursor = try XCTUnwrap(initial["cursor"] as? String)
        let args: [String: Value] = ["chat_id": "chat1", "cursor": .string(cursor)]
        try fixture.execute("UPDATE message SET date_edited = 12, is_delivered = 1 WHERE ROWID = 1")
        for id in [2, 3] {
            try fixture.insertMessage(rowId: id, guid: "r\(id)", date: 43, isFromMe: false,
                                      associatedMessageType: id * 1000, associatedMessageGuid: "p:0/one")
            try fixture.joinChatMessage(chatId: 1, messageId: id)
        }
        for _ in 0..<2 {
            let page = try decodeJSONDictionary(from: await feed.read(args))
            XCTAssertFalse(String(describing: page).contains("private"))
            let changes = try decodeJSONArray(page["changes"])
            XCTAssertEqual(changes.compactMap { $0["kind"] as? String },
                           ["edited", "delivered", "reaction_added", "reaction_removed"])
            XCTAssertEqual(changes.last?["reaction"] as? String, "❤️")
            XCTAssertEqual(changes.last?["target"] as? String, "msg_1")
            let next = try XCTUnwrap(page["cursor"] as? String)
            let again = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1", "cursor": .string(next)]))
            XCTAssertTrue(try decodeJSONArray(again["changes"]).isEmpty)
        }
        try fixture.execute("UPDATE message SET date_retracted = 13, text = NULL WHERE ROWID = 1")
        let final = try decodeJSONDictionary(from: await feed.read(args))
        XCTAssertEqual(try decodeJSONArray(final["changes"]).first?["kind"] as? String, "unsent")
        let restarted = ChangeFeed(db: fixture.database())
        let reset = try decodeJSONDictionary(from: await restarted.read(args))
        XCTAssertEqual(reset["gap"] as? Bool, true)
        XCTAssertTrue(try decodeJSONArray(reset["changes"]).isEmpty)
    }

    func testWindowOverflowAndWrongChat() async throws {
        let fixture = try directChatFixture(name: "change-gap")
        try fixture.insertChat(rowId: 2, guid: "second")
        let feed = ChangeFeed(db: fixture.database(), window: 2)
        for id in 1...3 {
            try fixture.insertMessage(rowId: id, guid: "g\(id)", date: 42, isFromMe: false)
        }
        try fixture.joinChatMessage(chatId: 1, messageId: 1)
        let start = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1"]))
        let cursor = try XCTUnwrap(start["cursor"] as? String)
        do {
            _ = try await feed.read(["chat_id": "chat2", "cursor": .string(cursor)])
            XCTFail("cross-chat cursor accepted")
        } catch let error as ToolFailure { XCTAssertEqual(error.code, "invalid_cursor") }
        try fixture.joinChatMessage(chatId: 1, messageId: 2)
        try fixture.joinChatMessage(chatId: 1, messageId: 3)
        let page = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1", "cursor": .string(cursor)]))
        XCTAssertEqual(page["gap"] as? Bool, true)
        XCTAssertTrue(try decodeJSONArray(page["changes"]).isEmpty)
    }
}
