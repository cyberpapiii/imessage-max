import MCP
import XCTest
@testable import iMessageMax

final class ConversationSemanticsTests: XCTestCase {
    private func root(_ fixture: ToolTestDatabase) async throws -> [String: Any] {
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())
        let page = try decodeJSONDictionary(from: await tool.execute(args: ["chat_id": "chat1"]))
        return try XCTUnwrap(decodeJSONArray(page["messages"]).first { $0["id"] as? String == "msg_1" })
    }

    func testThreadedReactionsDoNotCountAsRepliesOrImpersonatePeer() async throws {
        let f = try directChatFixture()
        try f.insertMessage(rowId: 1, guid: "root", text: "one", date: 1, isFromMe: true)
        try f.joinChatMessage(chatId: 1, messageId: 1)
        for id in 2...4 {
            try f.insertMessage(rowId: id, guid: "r\(id)", date: Int64(id), isFromMe: id > 2,
                                handleId: id == 4 ? nil : 1, associatedMessageType: id == 4 ? 3000 : 2000,
                                associatedMessageGuid: "p:0/root", threadOriginatorGuid: "root")
            try f.joinChatMessage(chatId: 1, messageId: id)
            if id == 3 {
                let row = try await root(f)
                XCTAssertEqual(row["reactions"] as? [String], ["❤️ alice", "❤️ me"])
                XCTAssertNil(row["reply_count"])
            }
        }
        try f.insertMessage(rowId: 5, guid: "event", date: 5, isFromMe: true, itemType: 2,
                            groupTitle: "test", threadOriginatorGuid: "root")
        try f.insertMessage(rowId: 6, guid: "answer", text: "yes", date: 6, isFromMe: false,
                            handleId: 1, threadOriginatorGuid: "root")
        for id in 5...6 { try f.joinChatMessage(chatId: 1, messageId: id) }
        let row = try await root(f)
        XCTAssertEqual(row["reactions"] as? [String], ["❤️ alice"])
        XCTAssertEqual(row["reply_count"] as? Int, 1)
    }

    func testRemovalIsScopedToPartIncludingBalloonAndLegacyMainBody() async throws {
        let f = try directChatFixture()
        try f.insertMessage(rowId: 1, guid: "root", text: "one", date: 1, isFromMe: true)
        try f.joinChatMessage(chatId: 1, messageId: 1)
        for (offset, reference) in ["root", "p:2/root", "bp:root", "p:0/root", "bp:root"].enumerated() {
            let id = offset + 2
            try f.insertMessage(rowId: id, guid: "r\(id)", date: 2, isFromMe: false,
                                handleId: 1, associatedMessageType: offset < 3 ? 2001 : 3001,
                                associatedMessageGuid: reference)
            try f.joinChatMessage(chatId: 1, messageId: id)
            let row = try await root(f)
            XCTAssertEqual(row["reactions"] as? [String], Array(repeating: "👍 alice", count: [1, 2, 3, 2, 1][offset]))
        }
    }

    private func receiptFixture() throws -> ToolTestDatabase {
        let f = try directChatFixture()
        try f.execute("""
            ALTER TABLE message ADD COLUMN service TEXT DEFAULT 'iMessage';
            ALTER TABLE message ADD COLUMN date_delivered INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN date_read INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN is_delivered INTEGER DEFAULT 0;
            """)
        try f.insertMessage(rowId: 1, guid: "root", text: "needle", date: 1_000_000_000, isFromMe: true)
        try f.joinChatMessage(chatId: 1, messageId: 1)
        return f
    }

    func testReceiptFieldsAreOptInAcrossHistoryTools() async throws {
        let f = try receiptFixture()
        try f.execute("UPDATE message SET date_delivered = 2000000000, date_read = 3000000000")
        let db = f.database()
        let original = try await root(f)
        for field in ["read_at", "delivered_at", "delivered"] { XCTAssertNil(original[field]) }
        let page = try await callTool("get_messages", ["chat_id": "chat1", "include_receipts": true], database: db)
        let delta = try await callTool("get_messages_since", ["since_rowid": 0, "include_receipts": true], database: db)
        let search = try await callTool("search", ["query": "needle", "include_receipts": true], database: db)
        for (response, key) in [(page, "messages"), (delta, "messages"), (search, "results")] {
            let row = try XCTUnwrap(decodeJSONArray(response[key]).first)
            XCTAssertEqual(row["delivered"] as? Bool, true)
            XCTAssertEqual(row["delivered_at"] as? String, "2001-01-01T00:00:02Z")
            XCTAssertEqual(row["read_at"] as? String, "2001-01-01T00:00:03Z")
        }
        let context = try await callTool("get_context", ["message_id": "msg_1", "include_receipts": true], database: db)
        let target = try XCTUnwrap(context["message"] as? [String: Any])
        XCTAssertEqual(target["read_at"] as? String, "2001-01-01T00:00:03Z")
    }

    func testUnknownIncomingActorIsNeverMe() async throws {
        let f = try directChatFixture()
        try f.insertMessage(rowId: 1, guid: "root", text: "one", date: 1, isFromMe: true)
        try f.joinChatMessage(chatId: 1, messageId: 1)
        try f.insertMessage(rowId: 2, guid: "r", date: 2, isFromMe: false,
                            associatedMessageType: 2000, associatedMessageGuid: "p:0/root")
        try f.joinChatMessage(chatId: 1, messageId: 2)
        let row = try await root(f)
        let reactions = try XCTUnwrap(row["reactions"] as? [String])
        XCTAssertEqual(reactions.count, 1)
        XCTAssertFalse(reactions.contains("❤️ me"))
    }

    func testReceiptsRequireDirectOutboundEvidence() throws {
        let f = try receiptFixture()
        try f.insertChat(rowId: 2, guid: "iMessage;+;group")
        try f.joinChatHandle(chatId: 2, handleId: 1)
        for id in 2...7 {
            try f.insertMessage(rowId: id, guid: "m\(id)", date: 10, isFromMe: id != 2, error: id == 3 ? 1 : 0)
            try f.joinChatMessage(chatId: id == 4 ? 2 : 1, messageId: id)
        }
        try f.execute("""
            UPDATE message SET date_read = 20, date_delivered = 20;
            UPDATE message SET service = 'SMS' WHERE ROWID = 5;
            UPDATE message SET date_read = 0, date_delivered = 0, is_delivered = 1 WHERE ROWID = 6;
            UPDATE message SET date_read = -1, date_delivered = 1 WHERE ROWID = 7;
            """)
        let receipts = try MessageReceipt.load(ids: Set(1...7), db: f.database())
        for id in 2...5 { XCTAssertNil(receipts[Int64(id)]) }
        XCTAssertEqual(receipts[6]?.delivered, true)
        XCTAssertNil(receipts[6]?.readAt)
        XCTAssertNil(receipts[6]?.deliveredAt)
        XCTAssertNil(receipts[7]?.delivered)
        XCTAssertNil(receipts[7]?.readAt)
        let old = try directChatFixture()
        XCTAssertTrue(try MessageReceipt.load(ids: [1], db: old.database()).isEmpty)
    }

    func testFeedSeparatesDeliveryAndReadAndDoesNotRepeatThem() async throws {
        let f = try receiptFixture()
        let feed = ChangeFeed(db: f.database())
        var args: [String: Value] = ["chat_id": "chat1"]
        for kind in ["baseline", "delivered", "read", "unchanged"] {
            if kind == "delivered" { try f.execute("UPDATE message SET date_delivered = 2000000000") }
            if kind == "read" { try f.execute("UPDATE message SET is_delivered = 1, date_read = 3000000000") }
            let page = try decodeJSONDictionary(from: await feed.read(args))
            args["cursor"] = .string(try XCTUnwrap(page["cursor"] as? String))
            let changes = try decodeJSONArray(page["changes"])
            if kind == "baseline" || kind == "unchanged" {
                XCTAssertTrue(changes.isEmpty)
            } else {
                XCTAssertEqual(changes.compactMap { $0["kind"] as? String }, [kind])
                XCTAssertEqual(changes.first?["\(kind)_at"] as? String,
                               kind == "read" ? "2001-01-01T00:00:03Z" : "2001-01-01T00:00:02Z")
            }
        }
    }
}
