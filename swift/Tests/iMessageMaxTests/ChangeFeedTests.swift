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

extension ChangeFeedTests {
    func testReactionTargetsOutsideWindowStayInChat() async throws {
        let f = try directChatFixture()
        try f.insertChat(rowId: 2, guid: "other")
        for id in 1...3 {
            try f.insertMessage(rowId: id, guid: "m\(id)", date: 1, isFromMe: true)
            try f.joinChatMessage(chatId: id == 2 ? 2 : 1, messageId: id)
        }
        let feed = ChangeFeed(db: f.database(), window: 3)
        let start = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1"]))
        let cursor = try XCTUnwrap(start["cursor"] as? String)
        for id in 4...5 {
            try f.insertMessage(rowId: id, guid: "r\(id)", date: 2, isFromMe: id == 4, handleId: 1,
                                associatedMessageType: id == 4 ? 2000 : 3000,
                                associatedMessageGuid: id == 4 ? "p:2/m1" : "bp:m2")
            try f.joinChatMessage(chatId: 1, messageId: id)
        }
        let page = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1", "cursor": .string(cursor)]))
        let changes = try decodeJSONArray(page["changes"])
        XCTAssertEqual(changes.first?["target"] as? String, "msg_1")
        XCTAssertEqual(changes.first?["target_part"] as? Int, 2)
        XCTAssertEqual(changes.first?["from"] as? String, "me")
        XCTAssertEqual(changes.last?["from"] as? String, "+15550000001")
        XCTAssertEqual(changes.last?["balloon"] as? Bool, true)
        XCTAssertNil(changes.last?["target"])
        XCTAssertNil(changes.last?["target_part"])
    }

    func testGroupEventsKeepMessageKindAndIdentifyParticipants() async throws {
        let f = try directChatFixture()
        try f.insertChat(rowId: 2, guid: "iMessage;+;team")
        try f.insertHandle(rowId: 2, handle: "+15550000002")
        let feed = ChangeFeed(db: f.database())
        let start = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat2"]))
        let cursor = try XCTUnwrap(start["cursor"] as? String)
        for (i, item) in [2, 1, 1, 3].enumerated() {
            try f.insertMessage(rowId: i + 1, guid: "e\(i)", date: 1, isFromMe: false, handleId: 1,
                                itemType: item, groupActionType: i == 2 ? 1 : 0,
                                groupTitle: item == 2 ? "Weekend" : nil, otherHandle: 2)
            try f.joinChatMessage(chatId: 2, messageId: i + 1)
        }
        let page = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat2", "cursor": .string(cursor)]))
        let changes = try decodeJSONArray(page["changes"])
        XCTAssertTrue(changes.allSatisfy { $0["kind"] as? String == "message" })
        let events = changes.compactMap { $0["event"] as? [String: Any] }
        XCTAssertEqual(events.compactMap { $0["type"] as? String }, ["rename", "participant_added", "participant_removed", "left"])
        XCTAssertEqual(events.first?["title"] as? String, "Weekend")
        XCTAssertEqual(events.dropFirst().first?["participant"] as? String, "+15550000002")
        XCTAssertEqual(changes.first?["from"] as? String, "+15550000001")
    }
}
