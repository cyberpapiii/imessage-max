import MCP
import XCTest
@testable import iMessageMax

final class RecentMessagesTests: XCTestCase {
    private func ending(_ chat: [String: Any]?) throws -> [[String: Any]] {
        try decodeJSONArray(try XCTUnwrap(chat)["recent_messages"])
    }

    private func say(
        _ f: ToolTestDatabase, _ id: Int, _ text: String?, day: Int, me: Bool = false, handle: Int = 1, chat: Int = 1
    ) throws {
        try f.insertMessage(rowId: id, guid: "g\(id)", text: text, date: fixtureDay(day), isFromMe: me, handleId: me ? nil : handle)
        try f.joinChatMessage(chatId: chat, messageId: id)
    }

    func testEndingsAreOffByDefaultAndWithinTheLimit() async throws {
        let f = try directChatFixture()
        for id in 1...14 { try say(f, id, "m\(id)", day: id) }
        let db = f.database()
        let plain = try await callTool("list_chats", [:], database: db)
        XCTAssertNil(try decodeJSONArray(plain["chats"]).first?["recent_messages"])
        for (asked, expected) in [(3, 3), (99, 10)] {
            let page = try await callTool("list_chats", ["recent_messages": .int(asked)], database: db)
            let ids = try ending(decodeJSONArray(page["chats"]).first).compactMap { $0["id"] as? String }
            XCTAssertEqual(ids, ((15 - expected)...14).map { "msg_\($0)" }, "oldest first, newest \(expected)")
        }
    }

    func testReactionsAndGroupEventsDoNotUseUpTheCount() async throws {
        let f = try directChatFixture()
        try say(f, 1, "are you coming?", day: 1)
        try say(f, 2, "nice photo", day: 2, me: true)
        try f.insertMessage(rowId: 3, guid: "r", date: fixtureDay(3), isFromMe: true, associatedMessageType: 2000, associatedMessageGuid: "p:0/g1")
        try f.insertMessage(rowId: 4, guid: "e", date: fixtureDay(4), isFromMe: false, handleId: 1, itemType: 2, groupTitle: "Trip")
        for id in [3, 4] { try f.joinChatMessage(chatId: 1, messageId: id) }

        let page = try await callTool("list_chats", ["recent_messages": 2], database: f.database())
        let messages = try ending(decodeJSONArray(page["chats"]).first)
        XCTAssertEqual(messages.compactMap { $0["text"] as? String }, ["are you coming?", "nice photo"])
        XCTAssertEqual(messages.compactMap { $0["from"] as? String }, ["Alice Smith", "Me"])
        XCTAssertEqual(messages.first?["reactions"] as? [String], ["❤️ Me"])
    }

    func testSinceChoosesTheChatsButNotTheirMessages() async throws {
        let f = try directChatFixture()
        try f.insertChat(rowId: 2, guid: "iMessage;-;quiet")
        try f.joinChatHandle(chatId: 2, handleId: 1)
        try say(f, 1, "can you send the address?", day: 1)
        try say(f, 2, "lol", day: 20)
        try say(f, 3, "old", day: 2, chat: 2)
        let since = try XCTUnwrap(TimeUtils.formatISO(AppleTime.toDate(fixtureDay(10))))
        let page = try await callTool("list_chats", ["since": .string(since), "recent_messages": 5], database: f.database())
        let chats = try decodeJSONArray(page["chats"])
        XCTAssertEqual(chats.compactMap { $0["id"] as? String }, ["chat1"])
        XCTAssertEqual(try ending(chats.first).compactMap { $0["id"] as? String }, ["msg_1", "msg_2"])
    }

    func testEachMessageSaysWhatIsNeededToJudgeIt() async throws {
        let f = try directChatFixture()
        try say(f, 1, "which day?", day: 1)
        try f.insertMessage(rowId: 2, guid: "g2", text: "friday", date: fixtureDay(2), isFromMe: true, threadOriginatorGuid: "g1")
        try say(f, 3, String(repeating: "x", count: 1_000), day: 3)
        try f.insertMessage(rowId: 4, guid: "g4", date: fixtureDay(4), isFromMe: false, handleId: 1, dateRetracted: 1)
        try say(f, 5, "\u{FFFC}", day: 5)
        try f.insertAttachment(rowId: 1, filename: "a.jpg", mimeType: "image/jpeg", uti: "public.jpeg")
        try f.joinMessageAttachment(messageId: 5, attachmentId: 1)
        for (id, key, value) in [(6, "IMAudioTranscription", "call me back?"), (7, "__kIMMentionConfirmedMention", "me@example.org")] {
            let body = NSArchiver.archivedData(withRootObject: NSAttributedString(
                string: id == 6 ? "\u{FFFC}" : "ping", attributes: [.init(key): value]))
            try f.insertMessage(rowId: id, guid: "g\(id)", date: fixtureDay(id), isFromMe: false, handleId: 1, attributedBody: body)
        }
        for id in [2, 4, 6, 7] { try f.joinChatMessage(chatId: 1, messageId: id) }
        for column in ["destination_caller_id TEXT", "is_audio_message INTEGER"] { try f.execute("ALTER TABLE message ADD COLUMN \(column)") }
        try f.execute("UPDATE message SET destination_caller_id='me@example.org',is_audio_message=(ROWID=6)")

        let page = try await callTool("list_chats", ["recent_messages": 10], database: f.database())
        let messages = try ending(decodeJSONArray(page["chats"]).first)
        XCTAssertEqual(messages.count, 7)
        XCTAssertEqual(messages[1]["reply_to"] as? String, "msg_1")
        XCTAssertEqual((messages[2]["text"] as? String)?.count, RecentMessages.maxTextLength)
        XCTAssertEqual(messages[3]["text"] as? String, "[Unsent]")
        XCTAssertEqual(messages[4]["text"] as? String, "[Photo]")
        XCTAssertEqual(messages[5]["text"] as? String, "[Audio] call me back?")
        XCTAssertEqual(messages.map { $0["mentions_me"] as? Bool == true }, [false, false, false, false, false, false, true])
    }

    func testAPageWithEndingsHoldsFiftyChatsAndTheCursorReachesTheRest() async throws {
        let f = try ToolTestDatabase(name: "endings-page")
        try f.insertHandle(rowId: 1, handle: "+15550000001")
        for id in 1...53 {
            try f.insertChat(rowId: id, guid: "c\(id)")
            try f.joinChatHandle(chatId: id, handleId: 1)
            if id > 1 { try say(f, id, "m\(id)", day: id, chat: id) }
        }
        let db = f.database()
        let first = try await callTool("list_chats", ["limit": 100, "recent_messages": 1], database: db)
        let chats = try decodeJSONArray(first["chats"])
        XCTAssertEqual(chats.count, 50)
        for chat in chats {
            let number = try XCTUnwrap(chat["id"] as? String).dropFirst(4)
            XCTAssertEqual(try ending(chat).compactMap { $0["id"] as? String }, ["msg_\(number)"])
        }
        let cursor = try XCTUnwrap(first["cursor"] as? String)
        let rest = try await callTool("list_chats", ["limit": 100, "recent_messages": 1, "cursor": .string(cursor)], database: db)
        XCTAssertEqual(try itemIds(rest, "chats"), ["chat3", "chat2", "chat1"])
        XCTAssertEqual(try ending(decodeJSONArray(rest["chats"]).last).count, 0, "a chat with no messages")
        let queries = try await countQueries { _ = try await callTool("list_chats", ["limit": 50, "recent_messages": 10], database: db) }
        XCTAssertLessThan(queries, 20, "the endings must not be read one chat at a time")
    }

    func testSharedDatesKeepTheirOrderAndRepliesCanPointOutsideTheEnding() async throws {
        let f = try directChatFixture()
        try say(f, 1, "question", day: 1)
        for id in 2...4 { try say(f, id, "m\(id)", day: 2) }
        try f.insertMessage(rowId: 5, guid: "g5", text: "answer", date: fixtureDay(2), isFromMe: true, threadOriginatorGuid: "g1")
        try f.joinChatMessage(chatId: 1, messageId: 5)
        let page = try await callTool("list_chats", ["recent_messages": 3], database: f.database())
        let messages = try ending(decodeJSONArray(page["chats"]).first)
        XCTAssertEqual(messages.compactMap { $0["id"] as? String }, ["msg_3", "msg_4", "msg_5"])
        XCTAssertEqual(messages.last?["reply_to"] as? String, "msg_1")
        XCTAssertEqual(messages.last?["ts"] as? String, TimeUtils.formatISO(AppleTime.toDate(fixtureDay(2))))
    }

    func testEndingsAreReadChatByChatAndNotFromEveryMessage() throws {
        let f = try directChatFixture()
        try f.execute("CREATE INDEX by_chat ON chat_message_join(chat_id); CREATE INDEX by_message ON chat_message_join(message_id);")
        let db = f.database()
        let sql = RecentMessages.sql(chats: 3, count: 8, schema: try db.schema())
        let plan = try db.query("EXPLAIN QUERY PLAN " + sql, params: [Int64(1), Int64(2), Int64(3)]) { $0.string(3) ?? "" }
        XCTAssertFalse(plan.contains { $0.hasPrefix("SCAN m") || $0.hasPrefix("SCAN cmj") }, plan.joined(separator: "\n"))
        XCTAssertTrue(plan.contains { $0.hasPrefix("SEARCH m USING INTEGER PRIMARY KEY") }, plan.joined(separator: "\n"))
    }

    func testToolsSayWhatAwaitingReplyMeans() throws {
        for name in ["list_chats", "get_active_conversations", "get_chat_details"] {
            let tool = try XCTUnwrap(makeTestCatalog().definition(named: name)).tool
            XCTAssertTrue(tool.description?.contains(AwaitingReply.meaning) == true, name)
        }
    }
}
