import XCTest
import MCP
@testable import iMessageMax

final class GetMessagesToolTests: XCTestCase {
    func testExactChatIdReturnsMessagesAndTheSameNameListChatsGives() async throws {
        let fixture = try makeGetMessagesFixture()
        let resolver = makeSeededResolver()
        let tool = GetMessagesTool(db: fixture.database(), resolver: resolver)

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: ["chat_id": .string("chat20")])
        )

        let chat = try XCTUnwrap(response["chat"] as? [String: Any])
        XCTAssertEqual(chat["id"] as? String, "chat20")
        let listed = try await ListChatsTool.execute(db: fixture.database(), resolver: resolver)
        let listedName = try XCTUnwrap(listed.chats.first { $0.id == "chat20" }?.name)
        XCTAssertEqual(chat["name"] as? String, listedName)

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        XCTAssertEqual(messages.count, 4)
    }

    func testParticipantsResolutionPrefersUniqueGroupMatch() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "participants": .array([.string("Alice"), .string("Bob")]),
                "limit": .int(10),
            ])
        )

        let chat = try XCTUnwrap(response["chat"] as? [String: Any])
        XCTAssertEqual(chat["id"] as? String, "chat20")
    }

    func testParticipantsResolutionReturnsAmbiguousErrorWhenMultipleChatsMatch() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        do {
            _ = try await tool.execute(args: [
                "participants": .array([.string("Bob")]),
            ])
            XCTFail("Expected ambiguous participant error")
        } catch let error as ToolFailure {
            let payload = try decodeJSONDictionary(from: error.content)
            XCTAssertEqual(payload["error"] as? String, "ambiguous_participants")
            let names = try decodeJSONArray(payload["candidates"]).compactMap { $0["name"] as? String }
            XCTAssertFalse(names.isEmpty)
            XCTAssertFalse(names.contains("(Unnamed)"), "unnamed chats get the generated name: \(names)")
        }
    }

    func testFromPersonContainsAndHasFiltersWorkTogether() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "from_person": .string("Bob"),
                "contains": .string("volcano"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["id"] as? String, "msg_200")

        let linksResponse = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "has": .string("links"),
                "limit": .int(10),
            ])
        )
        let linkMessages = try decodeJSONArray(try XCTUnwrap(linksResponse["messages"]))
        XCTAssertEqual(linkMessages.count, 1)
        XCTAssertEqual(linkMessages.first?["id"] as? String, "msg_201")
    }

    /// Recent macOS leaves message.text NULL and keeps the words only in
    /// attributedBody; `contains` must still find them, and must not match the
    /// blob's own class names.
    func testContainsMatchesTextStoredOnlyInAttributedBody() async throws {
        let fixture = try ToolTestDatabase(name: "get-messages-contains-blob")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;+15550000001")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        let base = AppleTime.fromDate(Date().addingTimeInterval(-3600))
        for (rowId, words) in [(1, "Volcano trip on Friday"), (2, "nothing to see")] {
            try fixture.insertMessage(
                rowId: rowId, guid: "g\(rowId)", date: base + Int64(rowId), isFromMe: false, handleId: 1,
                attributedBody: typedstreamBlob(payload: Array(words.utf8))
            )
            try fixture.joinChatMessage(chatId: 1, messageId: rowId)
        }
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        func ids(containing term: String) async throws -> [String] {
            let response = try decodeJSONDictionary(from:
                await tool.execute(args: ["chat_id": .string("chat1"), "contains": .string(term)])
            )
            return try decodeJSONArray(response["messages"]).compactMap { $0["id"] as? String }
        }
        let volcano = try await ids(containing: "volcano")
        XCTAssertEqual(volcano, ["msg_1"])
        let className = try await ids(containing: "string")
        XCTAssertEqual(className, [], "NSString in the blob is not message text")
    }

    func testUnresolvedFromPersonFiltersInsteadOfReturningEveryone() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        for person in ["nobody@example.com", "Zed Nobody"] {
            let response = try decodeJSONDictionary(from:
                await tool.execute(args: ["chat_id": .string("chat20"), "from_person": .string(person)])
            )
            XCTAssertEqual(try decodeJSONArray(try XCTUnwrap(response["messages"])).count, 0, person)
        }
    }

    func testReactionsAndAttachmentMediaSummariesAreIncluded() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver(), allowedRoots: [FileManager.default.temporaryDirectory.path])

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let target = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_201" }))

        let reactions = try XCTUnwrap(target["reactions"] as? [String])
        XCTAssertEqual(reactions, ["❤️ alice", "🥕 bob", "🩵 sticker me"])

        let media = try decodeJSONArray(target["media"])
        XCTAssertEqual(media.count, 1)
        XCTAssertEqual(media.first?["id"] as? String, "att900")
        XCTAssertEqual(media.first?["type"] as? String, "image")
    }

    func testReplyToAndReplyCountAreSurfaced() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let byId = Dictionary(uniqueKeysWithValues: messages.compactMap { row -> (String, [String: Any])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, row)
        })

        let reply = try XCTUnwrap(byId["msg_203"])
        XCTAssertEqual(reply["reply_to"] as? String, "msg_201")

        let origin = try XCTUnwrap(byId["msg_201"])
        XCTAssertEqual(origin["reply_count"] as? Int, 1)

        let unrelated = try XCTUnwrap(byId["msg_202"])
        XCTAssertFalse(unrelated.keys.contains("reply_to"))
        XCTAssertFalse(unrelated.keys.contains("reply_count"))
    }

    func testEditedFlagIsSurfacedWhenDateEditedIsSet() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let edited = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_202" }))
        XCTAssertEqual(edited["edited"] as? Bool, true)

        let untouched = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_201" }))
        XCTAssertFalse(untouched.keys.contains("edited"))
    }

    func testRemovalCancelsEarlierMatchingReaction() async throws {
        let fixture = try makeGetMessagesFixture()
        let base: Int64 = 1_000_000_000_000
        let minute: Int64 = 60 * 1_000_000_000
        try fixture.insertMessage(
            rowId: 403,
            guid: "reaction-love-removed",
            text: nil,
            date: base + (5 * minute),
            isFromMe: false,
            handleId: 1,
            associatedMessageType: 3000,
            associatedMessageGuid: "gm201"
        )
        try fixture.joinChatMessage(chatId: 20, messageId: 403)

        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())
        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let target = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_201" }))
        let reactions = try XCTUnwrap(target["reactions"] as? [String])
        XCTAssertEqual(reactions, ["🥕 bob", "🩵 sticker me"])
    }

    func testTapbackOnALinkPreviewBalloonIsShown() async throws {
        let fixture = try makeGetMessagesFixture()
        let base: Int64 = 1_000_000_000_000
        let minute: Int64 = 60 * 1_000_000_000
        try fixture.insertMessage(
            rowId: 405,
            guid: "reaction-on-balloon",
            text: nil,
            date: base + (6 * minute),
            isFromMe: false,
            handleId: 1,
            associatedMessageType: 2003,
            associatedMessageGuid: "bp:gm202"
        )
        try fixture.joinChatMessage(chatId: 20, messageId: 405)

        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())
        let response = try decodeJSONDictionary(from:
            await tool.execute(args: ["chat_id": .string("chat20"), "limit": .int(10)])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let target = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_202" }))
        XCTAssertEqual(target["reactions"] as? [String], ["😂 alice"])
    }

    func testRemovalBeforeAddKeepsReaction() async throws {
        let fixture = try makeGetMessagesFixture()
        let base: Int64 = 1_000_000_000_000
        let minute: Int64 = 60 * 1_000_000_000
        try fixture.insertMessage(
            rowId: 404,
            guid: "reaction-love-removed-early",
            text: nil,
            date: base + (2 * minute),
            isFromMe: false,
            handleId: 1,
            associatedMessageType: 3000,
            associatedMessageGuid: "gm201"
        )
        try fixture.joinChatMessage(chatId: 20, messageId: 404)

        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())
        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let target = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_201" }))
        let reactions = try XCTUnwrap(target["reactions"] as? [String])
        XCTAssertEqual(reactions, ["❤️ alice", "🥕 bob", "🩵 sticker me"])
    }

    func testUnansweredAndSessionFiltersWork() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let unanswered = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "unanswered": .bool(true),
                "limit": .int(10),
            ])
        )

        let unansweredMessages = try decodeJSONArray(try XCTUnwrap(unanswered["messages"]))
        XCTAssertEqual(unansweredMessages.count, 1)
        XCTAssertEqual(unansweredMessages.first?["id"] as? String, "msg_203")

        let fullResponse = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(10),
            ])
        )
        let sessions = try decodeJSONArray(try XCTUnwrap(fullResponse["sessions"]))
        XCTAssertEqual(sessions.count, 2)
        let fullMessages = try decodeJSONArray(try XCTUnwrap(fullResponse["messages"]))
        let sessionStartMessage = try XCTUnwrap(fullMessages.first(where: { $0["id"] as? String == "msg_202" }))
        XCTAssertEqual(sessionStartMessage["session_gap_hours"] as? Double, 16.0)

        let sessionFiltered = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "session": .string("session_2"),
                "limit": .int(10),
            ])
        )

        let filteredMessages = try decodeJSONArray(try XCTUnwrap(sessionFiltered["messages"]))
        XCTAssertEqual(Set(filteredMessages.compactMap { $0["id"] as? String }), Set(["msg_202", "msg_203"]))
    }

    func testCursorPaginatesMessages() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let firstPage = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(1),
            ])
        )

        let firstMessages = try decodeJSONArray(try XCTUnwrap(firstPage["messages"]))
        XCTAssertEqual(firstMessages.count, 1)
        XCTAssertEqual(firstMessages.first?["id"] as? String, "msg_203")
        let cursor = try XCTUnwrap(firstPage["cursor"] as? String)

        let secondPage = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat20"),
                "limit": .int(1),
                "cursor": .string(cursor),
            ])
        )

        let secondMessages = try decodeJSONArray(try XCTUnwrap(secondPage["messages"]))
        XCTAssertEqual(secondMessages.count, 1)
        XCTAssertEqual(secondMessages.first?["id"] as? String, "msg_202")
    }

    func testMediaTruncatedWhenEnrichableImagesExceedMaxMedia() async throws {
        let fixture = try makeMediaTruncationFixture(imageCount: 11)
        let tool = GetMessagesTool(
            db: fixture.database(),
            resolver: makeSeededResolver(),
            allowedRoots: [FileManager.default.temporaryDirectory.path]
        )

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat40"),
                "limit": .int(10),
            ])
        )

        XCTAssertEqual(response["media_truncated"] as? Bool, true)
        XCTAssertEqual(response["media_total"] as? Int, 11)
        XCTAssertEqual(response["media_included"] as? Int, 10)

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let target = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_401" }))
        let media = try decodeJSONArray(target["media"])
        XCTAssertEqual(media.count, 10)

        let attachments = try decodeJSONArray(target["attachments"])
        XCTAssertFalse(attachments.isEmpty)
        XCTAssertNotNil(attachments.first?["id"] as? String)
    }

    func testChatIdWildcardDoesNotMatchEveryChat() async throws {
        let fixture = try makeGetMessagesFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        for wildcard in ["%", "_", "", "   "] {
            do {
                _ = try await tool.execute(args: ["chat_id": .string(wildcard)])
                XCTFail("chat_id \(wildcard.debugDescription) must not resolve to a chat")
            } catch let error as ToolFailure {
                let payload = try decodeJSONDictionary(from: error.content)
                XCTAssertEqual(
                    payload["error"] as? String, "chat_not_found",
                    "chat_id \(wildcard.debugDescription) should be a chat_not_found error"
                )
            }
        }
    }

    func testChatIdLiteralPercentInGuidStillMatches() async throws {
        let fixture = try makeGetMessagesFixture()
        try fixture.insertChat(rowId: 50, guid: "iMessage;-;50%_off", displayName: "Percent Chat")
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: ["chat_id": .string("50%_off")])
        )

        let chat = try XCTUnwrap(response["chat"] as? [String: Any])
        XCTAssertEqual(chat["id"] as? String, "chat50")
    }

    func testMoreAndCursorAgreeOnNullDatePageBoundary() async throws {
        let fixture = try ToolTestDatabase(name: "get-messages-null-date")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertChat(rowId: 7, guid: "null-date-chat", displayName: "Null Date")
        try fixture.joinChatHandle(chatId: 7, handleId: 1)

        let base: Int64 = 1_000_000_000_000
        for messageId in 1...4 {
            try fixture.insertMessage(
                rowId: messageId,
                guid: "null-date-\(messageId)",
                text: "msg \(messageId)",
                date: base + Int64(messageId) * 1_000_000_000,
                isFromMe: false,
                handleId: 1
            )
            try fixture.joinChatMessage(chatId: 7, messageId: messageId)
        }
        try fixture.execute("UPDATE message SET date = NULL WHERE ROWID IN (1, 4)")

        let tool = GetMessagesTool(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))
        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat7"),
                "limit": .int(3),
            ])
        )
        XCTAssertEqual(try decodeJSONArray(response["messages"]).count, 3)
        XCTAssertEqual(
            response["more"] as? Bool,
            response["cursor"] != nil && !(response["cursor"] is NSNull)
        )
    }

    func testGroupEventsAreRenderedAsEventObjects() async throws {
        let fixture = try makeGroupEventFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat40"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let byId = Dictionary(uniqueKeysWithValues: messages.compactMap { row -> (String, [String: Any])? in
            guard let id = row["id"] as? String else { return nil }
            return (id, row)
        })

        try assertGroupEvent(byId["msg_500"], type: "rename", title: "Trip")
        try assertGroupEvent(byId["msg_501"], type: "participant_added", participant: "Bob Brown")
        try assertGroupEvent(byId["msg_502"], type: "participant_removed", participant: "Bob Brown")
        try assertGroupEvent(byId["msg_503"], type: "left")
        try assertGroupEvent(byId["msg_504"], type: "other", itemType: 5)
    }

    func testOrdinaryMessagesHaveNoEventKey() async throws {
        let fixture = try makeGroupEventFixture()
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())

        let response = try decodeJSONDictionary(from:
            await tool.execute(args: [
                "chat_id": .string("chat40"),
                "limit": .int(10),
            ])
        )

        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        let ordinary = try XCTUnwrap(messages.first(where: { $0["id"] as? String == "msg_499" }))
        XCTAssertFalse(ordinary.keys.contains("event"))
    }

    func testExplicitChatIdIgnoresIsFiltered() async throws {
        let fixture = try ToolTestDatabase(name: "get-messages-filtered")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertChat(
            rowId: 9,
            guid: "explicit-filtered",
            displayName: "Filtered Chat",
            isFiltered: 1
        )
        try fixture.joinChatHandle(chatId: 9, handleId: 1)
        try fixture.insertMessage(
            rowId: 1,
            guid: "explicit-filtered-msg",
            text: "still visible",
            date: AppleTime.fromDate(Date()),
            isFromMe: false,
            handleId: 1
        )
        try fixture.joinChatMessage(chatId: 9, messageId: 1)

        let tool = GetMessagesTool(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))
        let response = try decodeJSONDictionary(from:
            await tool.execute(args: ["chat_id": .string("chat9")])
        )
        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?["text"] as? String, "still visible")
    }

    func testMissingReplyAndEditColumnsDegradeToPlainMessages() async throws {
        let fixture = try makeGetMessagesFixture()
        try fixture.execute("ALTER TABLE message DROP COLUMN thread_originator_guid")
        try fixture.execute("ALTER TABLE message DROP COLUMN date_edited")
        try fixture.execute("ALTER TABLE message DROP COLUMN associated_message_emoji")
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver())
        let response = try decodeJSONDictionary(from:
            await tool.execute(args: ["chat_id": .string("chat20")])
        )
        let messages = try decodeJSONArray(try XCTUnwrap(response["messages"]))
        XCTAssertEqual(messages.count, 4)
        for message in messages {
            XCTAssertNil(message["reply_to"])
            XCTAssertNil(message["reply_count"])
            XCTAssertNil(message["edited"])
        }
    }

    func testUnansweredPagesPastNonQuestions() async throws {
        let fixture = try directChatFixture(name: "unanswered-paging")
        let base = AppleTime.fromDate(Date()) - 1_000 * appleMinute
        try fixture.insertMessage(rowId: 1, guid: "Q", text: "are you coming?", date: base, isFromMe: true)
        try fixture.joinChatMessage(chatId: 1, messageId: 1)
        for row in 2...5 {
            try fixture.insertMessage(rowId: row, guid: "N\(row)", text: "note \(row)", date: base + Int64(row) * appleMinute, isFromMe: true)
            try fixture.joinChatMessage(chatId: 1, messageId: row)
        }

        let found = try await collectPages(
            "get_messages", ["chat_id": "chat1", "unanswered": true, "limit": 1], resultsKey: "messages", database: fixture.database()
        )
        XCTAssertEqual(found.ids, ["msg_1"])
    }

    func testParticipantsFindTheOnlyChatWithEveryoneBehindTenNewerCandidates() async throws {
        let fixture = try participantsFixture()
        let page = try await callTool(
            "get_messages", ["participants": ["Alice", "Bob"]], database: fixture.database(),
            resolver: ContactResolver(seedCache: aliceAndBob)
        )
        XCTAssertEqual((page["chat"] as? [String: Any])?["id"] as? String, "chat20")
    }

    func testAnUnresolvedParticipantIsAnError() async throws {
        let fixture = try participantsFixture()
        let body = try await callTool(
            "get_messages", ["participants": ["Alice", "Bob", "Nobody Known"]], database: fixture.database(),
            resolver: ContactResolver(seedCache: aliceAndBob)
        )
        XCTAssertEqual(body["error"] as? String, "invalid_participants")
        XCTAssertTrue((body["message"] as? String ?? "").contains("Nobody Known"), "\(body)")
    }

    func testParticipantsAcceptAnEmailInAnyCase() async throws {
        let fixture = try participantsFixture()
        let page = try await callTool("get_messages", ["participants": ["Pat@Example.com"]], database: fixture.database())
        XCTAssertEqual((page["chat"] as? [String: Any])?["id"] as? String, "chat30")
    }

    func testUnansweredTreatsAskingPhraseEndingsAsQuestions() async throws {
        let fixture = try directChatFixture(name: "unanswered-phrases")
        let texts = [
            "send me the address, lmk",
            "pick it up on the way, can you",
            "Let Me Know  ",
            "here's the draft, thoughts",
            "grab milk please",
            "sounds good",
            "see you at six",
        ]
        let base = AppleTime.fromDate(Date()) - 600 * appleMinute
        for (index, text) in texts.enumerated() {
            try fixture.insertMessage(rowId: index + 1, guid: "q\(index)", text: text, date: base + Int64(index) * 60 * appleMinute, isFromMe: true)
            try fixture.joinChatMessage(chatId: 1, messageId: index + 1)
        }

        let json = try await callTool("get_messages", ["chat_id": "chat1", "unanswered": true], database: fixture.database())
        XCTAssertEqual(Set(try itemIds(json, "messages")), ["msg_1", "msg_2", "msg_3", "msg_4", "msg_5"])
    }

    func testAGroupEventDoesNotAnswerAQuestion() async throws {
        let fixture = try ToolTestDatabase(name: "unanswered-event")
        for row in 1...2 { try fixture.insertHandle(rowId: row, handle: "+1555000000\(row)") }
        try fixture.insertChat(rowId: 1, guid: "iMessage;+;chat-group", displayName: "Group")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        try fixture.joinChatHandle(chatId: 1, handleId: 2)
        try fixture.insertChat(rowId: 2, guid: "iMessage;-;+15550000002")
        try fixture.joinChatHandle(chatId: 2, handleId: 2)
        let recent = AppleTime.fromDate(Date()) - 60 * appleMinute
        try fixture.insertMessage(rowId: 1, guid: "q1", text: "dinner at 7?", date: recent, isFromMe: true)
        try fixture.insertMessage(rowId: 2, guid: "e1", text: nil, date: recent + appleMinute, isFromMe: false, handleId: 1,
                                  itemType: 2, groupTitle: "Dinner Club")
        for row in 1...2 { try fixture.joinChatMessage(chatId: 1, messageId: row) }
        try fixture.insertMessage(rowId: 3, guid: "q2", text: "who is driving?", date: recent, isFromMe: true)
        try fixture.insertMessage(rowId: 4, guid: "r2", text: "me", date: recent + appleMinute, isFromMe: false, handleId: 2)
        for row in 3...4 { try fixture.joinChatMessage(chatId: 2, messageId: row) }

        let search = try await callTool("search", ["unanswered": true], database: fixture.database())
        XCTAssertEqual(try itemIds(search, "results"), ["msg_1"])

        let messages = try await callTool("get_messages", ["chat_id": "chat1", "unanswered": true], database: fixture.database())
        XCTAssertEqual(try itemIds(messages, "messages"), ["msg_1"])
        let answered = try await callTool("get_messages", ["chat_id": "chat2", "unanswered": true], database: fixture.database())
        XCTAssertEqual(try itemIds(answered, "messages"), [])
    }

    func testContainsReadsPastRowsThatOnlyMatchInTheBlobInOneCall() async throws {
        let fixture = try blobTextFixture(fillerCount: 300, hit: "a string quartet")
        let page = try await callTool("get_messages", ["chat_id": "chat1", "contains": "string"], database: fixture.database())
        XCTAssertEqual(try itemIds(page, "messages"), ["msg_1"])
        XCTAssertEqual(page["more"] as? Bool, false)
    }

    func testUnansweredReadsPastNonQuestionsInOneCall() async throws {
        let fixture = try directChatFixture(name: "unanswered-one-call")
        let base = AppleTime.fromDate(Date()) - 1_000 * appleMinute
        for row in 1...30 {
            try fixture.insertMessage(
                rowId: row, guid: "N\(row)", text: row == 1 ? "are you coming?" : "note \(row)",
                date: base + Int64(row) * appleMinute, isFromMe: true)
            try fixture.joinChatMessage(chatId: 1, messageId: row)
        }
        let page = try await callTool("get_messages", ["chat_id": "chat1", "unanswered": true, "limit": 1], database: fixture.database())
        XCTAssertEqual(try itemIds(page, "messages"), ["msg_1"])
    }

    func testContainsOutOfTimeHasACursorAndResumes() async throws {
        let fixture = try blobTextFixture(fillerCount: 1_200, hit: "a string quartet")
        let tool = GetMessagesTool(db: fixture.database(), resolver: makeSeededResolver(), scanBudget: .zero)
        var arguments: [String: Value] = ["chat_id": "chat1", "contains": "string", "limit": 1]
        var found: [String] = []
        for call in 1...3 {
            let page = try decodeJSONDictionary(from: await tool.execute(args: arguments))
            found += try itemIds(page, "messages")
            XCTAssertEqual(page["more"] as? Bool, true, "call \(call)")
            arguments["cursor"] = .string(try XCTUnwrap(page["cursor"] as? String))
        }
        XCTAssertEqual(found, ["msg_1"])
    }
    func testImagesOutsideTheSessionDoNotUseUpTheImageLimit() async throws {
        let fixture = try directChatFixture(name: "session-media")
        let hour = 60 * appleMinute
        var attachment = 0
        for (row, date, images) in [(1, fixtureDay(0), 3), (2, fixtureDay(0) + 10 * hour, 10)] {
            try fixture.insertMessage(rowId: row, guid: "S\(row)", text: "photos", date: date, isFromMe: false, handleId: 1)
            try fixture.joinChatMessage(chatId: 1, messageId: row)
            for _ in 0..<images {
                attachment += 1
                let image = try makeFixtureImage(width: 8, height: 8)
                try fixture.insertAttachment(rowId: attachment, filename: image.path, mimeType: "image/jpeg", uti: "public.jpeg")
                try fixture.joinMessageAttachment(messageId: row, attachmentId: attachment)
            }
        }
        let tool = GetMessagesTool(
            db: fixture.database(), resolver: makeSeededResolver(),
            allowedRoots: [FileManager.default.temporaryDirectory.path])
        let page = try decodeJSONDictionary(from: await tool.execute(args: ["chat_id": "chat1", "session": "session_1"]))
        let messages = try decodeJSONArray(page["messages"])
        XCTAssertEqual(messages.compactMap { $0["id"] as? String }, ["msg_1"])
        XCTAssertEqual(try decodeJSONArray(messages.first?["media"]).count, 3)
        XCTAssertNil(page["media_truncated"])
        XCTAssertEqual(try decodeJSONArray(page["sessions"]).compactMap { $0["session_id"] as? String }, ["session_1"])

        let none = try decodeJSONDictionary(from: await tool.execute(args: ["chat_id": "chat1", "session": "session_9"]))
        XCTAssertEqual(try decodeJSONArray(none["messages"]).count, 0)
        XCTAssertNotNil(none["suggestions"])
    }
}

private func assertGroupEvent(
    _ row: [String: Any]?,
    type: String,
    title: String? = nil,
    participant: String? = nil,
    itemType: Int? = nil,
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let row = try XCTUnwrap(row, file: file, line: line)
    XCTAssertTrue(row["text"] == nil || row["text"] is NSNull, file: file, line: line)
    let event = try XCTUnwrap(row["event"] as? [String: Any], file: file, line: line)
    XCTAssertEqual(event["type"] as? String, type, file: file, line: line)
    if let title {
        XCTAssertEqual(event["title"] as? String, title, file: file, line: line)
    } else {
        XCTAssertFalse(event.keys.contains("title"), file: file, line: line)
    }
    if let participant {
        XCTAssertEqual(event["participant"] as? String, participant, file: file, line: line)
    } else {
        XCTAssertFalse(event.keys.contains("participant"), file: file, line: line)
    }
    if let itemType {
        XCTAssertEqual(event["item_type"] as? Int, itemType, file: file, line: line)
    } else {
        XCTAssertFalse(event.keys.contains("item_type"), file: file, line: line)
    }
}

func makeGroupEventFixture() throws -> ToolTestDatabase {
    let fixture = try ToolTestDatabase(name: "get-messages-group-events")
    try fixture.insertHandle(rowId: 1, handle: "+15550000001")
    try fixture.insertHandle(rowId: 2, handle: "+15550000002")
    try fixture.insertChat(rowId: 40, guid: "chat-group-events-guid", displayName: "Events")
    try fixture.joinChatHandle(chatId: 40, handleId: 1)
    try fixture.joinChatHandle(chatId: 40, handleId: 2)

    let base: Int64 = 3_000_000_000_000
    let minute: Int64 = 60 * 1_000_000_000

    try fixture.insertMessage(
        rowId: 499,
        guid: "gm499",
        text: "hello group",
        date: base,
        isFromMe: false,
        handleId: 1
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 499)

    try fixture.insertMessage(
        rowId: 500,
        guid: "gm500",
        text: nil,
        date: base + minute,
        isFromMe: false,
        handleId: 1,
        itemType: 2,
        groupActionType: 0,
        groupTitle: "Trip",
        otherHandle: 0
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 500)

    try fixture.insertMessage(
        rowId: 501,
        guid: "gm501",
        text: nil,
        date: base + (2 * minute),
        isFromMe: false,
        handleId: 1,
        itemType: 1,
        groupActionType: 0,
        otherHandle: 2
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 501)

    try fixture.insertMessage(
        rowId: 502,
        guid: "gm502",
        text: nil,
        date: base + (3 * minute),
        isFromMe: false,
        handleId: 1,
        itemType: 1,
        groupActionType: 1,
        otherHandle: 2
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 502)

    try fixture.insertMessage(
        rowId: 503,
        guid: "gm503",
        text: nil,
        date: base + (4 * minute),
        isFromMe: false,
        handleId: 2,
        itemType: 3,
        groupActionType: 0,
        otherHandle: 0
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 503)

    try fixture.insertMessage(
        rowId: 504,
        guid: "gm504",
        text: nil,
        date: base + (5 * minute),
        isFromMe: false,
        handleId: nil,
        itemType: 5,
        groupActionType: 0,
        otherHandle: 0
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 504)

    return fixture
}

func makeGetMessagesFixture() throws -> ToolTestDatabase {
    let fixture = try ToolTestDatabase(name: "get-messages")
    let imageURL = try makeFixtureImage(name: "message-image.jpg")

    try fixture.insertHandle(rowId: 1, handle: "+15550000001")
    try fixture.insertHandle(rowId: 2, handle: "+15550000002")

    try fixture.insertChat(rowId: 10, guid: "chat-alice-guid", displayName: "Alice DM")
    try fixture.joinChatHandle(chatId: 10, handleId: 1)

    try fixture.insertChat(rowId: 20, guid: "chat-group-guid", displayName: nil)
    try fixture.joinChatHandle(chatId: 20, handleId: 1)
    try fixture.joinChatHandle(chatId: 20, handleId: 2)

    try fixture.insertChat(rowId: 30, guid: "chat-bob-guid", displayName: "Bob DM")
    try fixture.joinChatHandle(chatId: 30, handleId: 2)

    let base: Int64 = 1_000_000_000_000
    let minute: Int64 = 60 * 1_000_000_000
    let sixteenHours: Int64 = 16 * 60 * 60 * 1_000_000_000

    try fixture.insertMessage(rowId: 100, guid: "gm100", text: "alpha intro", date: base, isFromMe: false, handleId: 1)
    try fixture.joinChatMessage(chatId: 10, messageId: 100)

    try fixture.insertMessage(rowId: 200, guid: "gm200", text: "trip to costa rica volcano", date: base + minute, isFromMe: false, handleId: 2)
    try fixture.joinChatMessage(chatId: 20, messageId: 200)

    try fixture.insertMessage(rowId: 201, guid: "gm201", text: "volcano photos? http://example.com", date: base + (2 * minute), isFromMe: true)
    try fixture.joinChatMessage(chatId: 20, messageId: 201)

    try fixture.insertAttachment(
        rowId: 900,
        filename: imageURL.path,
        mimeType: "image/jpeg",
        uti: "public.jpeg",
        totalBytes: (try? FileManager.default.attributesOfItem(atPath: imageURL.path)[.size] as? Int) ?? 0,
        transferName: imageURL.lastPathComponent
    )
    try fixture.joinMessageAttachment(messageId: 201, attachmentId: 900)

    try fixture.insertMessage(rowId: 400, guid: "reaction-love", text: nil, date: base + (3 * minute), isFromMe: false, handleId: 1, associatedMessageType: 2000, associatedMessageGuid: "gm201")
    try fixture.joinChatMessage(chatId: 20, messageId: 400)

    try fixture.insertMessage(rowId: 401, guid: "reaction-carrot", text: nil, date: base + (3 * minute) + 1, isFromMe: false, handleId: 2, associatedMessageType: 2006, associatedMessageGuid: "p:0/gm201", associatedMessageEmoji: "🥕")
    try fixture.joinChatMessage(chatId: 20, messageId: 401)
    try fixture.insertMessage(rowId: 402, guid: "reaction-sticker", text: nil, date: base + (3 * minute) + 2, isFromMe: true, associatedMessageType: 2007, associatedMessageGuid: "p:0/gm201")
    try fixture.joinChatMessage(chatId: 20, messageId: 402)

    try fixture.insertMessage(rowId: 202, guid: "gm202", text: "packing list", date: base + sixteenHours, isFromMe: false, handleId: 1, dateEdited: base + sixteenHours + 30)
    try fixture.joinChatMessage(chatId: 20, messageId: 202)

    try fixture.insertMessage(rowId: 203, guid: "gm203", text: "let me know if this plan works?", date: base + sixteenHours + minute, isFromMe: true, threadOriginatorGuid: "gm201")
    try fixture.joinChatMessage(chatId: 20, messageId: 203)

    try fixture.insertMessage(rowId: 300, guid: "gm300", text: "trip planning notes", date: base + (4 * minute), isFromMe: false, handleId: 2)
    try fixture.joinChatMessage(chatId: 30, messageId: 300)

    return fixture
}

private func makeMediaTruncationFixture(imageCount: Int) throws -> ToolTestDatabase {
    let fixture = try ToolTestDatabase(name: "get-messages-media-truncation")
    try fixture.insertHandle(rowId: 1, handle: "+15550000001")
    try fixture.insertChat(rowId: 40, guid: "chat-media-guid", displayName: "Media Truncation")
    try fixture.joinChatHandle(chatId: 40, handleId: 1)

    let base: Int64 = 2_000_000_000_000
    try fixture.insertMessage(
        rowId: 401,
        guid: "gm401",
        text: "lots of photos",
        date: base,
        isFromMe: false,
        handleId: 1
    )
    try fixture.joinChatMessage(chatId: 40, messageId: 401)

    for index in 0..<imageCount {
        let imageURL = try makeFixtureImage(
            name: "truncation-\(index).jpg",
            width: 80,
            height: 60
        )
        let attachmentId = 1000 + index
        try fixture.insertAttachment(
            rowId: attachmentId,
            filename: imageURL.path,
            mimeType: "image/jpeg",
            uti: "public.jpeg",
            totalBytes: (try? FileManager.default.attributesOfItem(atPath: imageURL.path)[.size] as? Int) ?? 0,
            transferName: imageURL.lastPathComponent
        )
        try fixture.joinMessageAttachment(messageId: 401, attachmentId: attachmentId)
    }

    return fixture
}
