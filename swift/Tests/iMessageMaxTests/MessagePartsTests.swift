import MCP
import XCTest
@testable import iMessageMax

final class MessagePartsTests: XCTestCase {
    /// Two photos whose ROWID order is the reverse of the order they were
    /// sent in, then a caption: parts 0, 1 and 2.
    @available(macOS, deprecated: 10.13, message: "NSArchiver writes the format Messages uses.")
    private func body(files: [String] = ["file-b", "file-a"], caption: String? = "which one?") -> Data {
        let body = NSMutableAttributedString()
        func append(_ text: String, part: Int, file: String?) {
            var attributes: [NSAttributedString.Key: Any] = [.init("__kIMMessagePartAttributeName"): part]
            attributes[.init("__kIMFileTransferGUIDAttributeName")] = file
            body.append(NSAttributedString(string: text, attributes: attributes))
        }
        for (part, file) in files.enumerated() { append("\u{FFFC}", part: part, file: file) }
        if let caption { append(caption, part: files.count, file: nil) }
        return NSArchiver.archivedData(withRootObject: body)
    }

    private func fixture(_ body: Data) throws -> ToolTestDatabase {
        let f = try directChatFixture()
        try f.execute("""
            ALTER TABLE message ADD COLUMN thread_originator_part TEXT;
            ALTER TABLE message ADD COLUMN expressive_send_style_id TEXT;
            ALTER TABLE message ADD COLUMN subject TEXT;
            """)
        try f.insertMessage(rowId: 1, guid: "root", date: 1, isFromMe: true, attributedBody: body)
        try f.joinChatMessage(chatId: 1, messageId: 1)
        for (id, guid) in [(1, "file-a"), (2, "file-b")] {
            try f.insertAttachment(rowId: id, filename: "/tmp/\(guid).pdf", mimeType: "application/pdf", uti: "com.adobe.pdf")
            try f.execute("UPDATE attachment SET guid = '\(guid)' WHERE ROWID = \(id)")
            try f.joinMessageAttachment(messageId: 1, attachmentId: id)
        }
        return f
    }

    private func react(_ f: ToolTestDatabase, id: Int, _ reference: String, type: Int = 2000) throws {
        try f.insertMessage(rowId: id, guid: "r\(id)", date: Int64(id), isFromMe: false, handleId: 1,
                            associatedMessageType: type, associatedMessageGuid: reference)
        try f.joinChatMessage(chatId: 1, messageId: id)
    }

    @available(macOS, deprecated: 10.13)
    func testReactionsAndRepliesNameTheFileTheyAreFor() async throws {
        let f = try fixture(body())
        let feed = ChangeFeed(db: f.database())
        let start = try decodeJSONDictionary(from: await feed.read(["chat_id": "chat1"]))
        try react(f, id: 2, "p:0/root")
        try react(f, id: 3, "p:1/root", type: 2001)
        try react(f, id: 4, "p:1/root", type: 3001)
        try react(f, id: 5, "p:2/root", type: 2003)
        for (id, part) in [(6, "1:0:1"), (7, "2:0:10")] {
            try f.insertMessage(rowId: id, guid: "a\(id)", text: "answer", date: Int64(id), isFromMe: false,
                                handleId: 1, threadOriginatorGuid: "root")
            try f.joinChatMessage(chatId: 1, messageId: id)
            try f.execute("UPDATE message SET thread_originator_part = '\(part)' WHERE ROWID = \(id)")
        }
        let db = f.database()
        let page = try await callTool("get_messages", ["chat_id": "chat1"], database: db)
        let delta = try await callTool("get_messages_since", ["since_rowid": 0], database: db)
        for response in [page, delta] {
            let rows = try decodeJSONArray(response["messages"])
            func row(_ id: String) throws -> [String: Any] { try XCTUnwrap(rows.first { $0["id"] as? String == id }) }
            // att1 lost its only reaction, and the caption is not a file.
            let named = try XCTUnwrap(row("msg_1")["attachment_reactions"] as? [String: [String]])
            XCTAssertEqual(Array(named.keys), ["att2"])
            XCTAssertEqual(named["att2"]?.count, 1)
            XCTAssertEqual((try row("msg_1")["reactions"] as? [String])?.count, 2)
            XCTAssertEqual(try row("msg_6")["reply_to_attachment"] as? String, "att1")
            XCTAssertEqual(try row("msg_7")["reply_to"] as? String, "msg_1")
            XCTAssertNil(try row("msg_7")["reply_to_attachment"])
        }
        let changes = try decodeJSONArray(decodeJSONDictionary(from: await feed.read([
            "chat_id": "chat1", "cursor": .string(XCTUnwrap(start["cursor"] as? String)),
        ]))["changes"])
        XCTAssertEqual(changes.first?["target_attachment"] as? String, "att2")
        XCTAssertNil(changes.first { $0["target_part"] as? Int == 2 }?["target_attachment"])
    }

    @available(macOS, deprecated: 10.13)
    func testAReactionToTheWholeMessageNamesNoFile() async throws {
        let f = try fixture(body())
        try react(f, id: 2, "p:-1/root")
        try react(f, id: 3, "p:a/root", type: 2001)
        try react(f, id: 4, "p:0/root", type: 3000)
        let page = try await callTool("get_messages", ["chat_id": "chat1"], database: f.database())
        let root = try XCTUnwrap(decodeJSONArray(page["messages"]).first { $0["id"] as? String == "msg_1" })
        XCTAssertEqual((root["reactions"] as? [String])?.count, 2)
        XCTAssertNil(root["attachment_reactions"])
    }

    /// Without certainty the file is left out and the reaction stays.
    @available(macOS, deprecated: 10.13)
    func testUnknownFilesAreLeftOut() async throws {
        let bodies = [
            body(files: ["file-a"], caption: nil), body(files: ["gone", "file-a"]),
            Data(body().prefix(200)), Data("streamtyped".utf8),
        ]
        for body in bodies {
            let f = try fixture(body)
            try react(f, id: 2, "p:0/root")
            let page = try await callTool("get_messages", ["chat_id": "chat1"], database: f.database())
            let root = try XCTUnwrap(decodeJSONArray(page["messages"]).first { $0["id"] as? String == "msg_1" })
            XCTAssertEqual((root["reactions"] as? [String])?.count, 1)
            XCTAssertNil(root["attachment_reactions"])
        }
    }

    /// Senders control these bytes, so damaged ones must never crash.
    @available(macOS, deprecated: 10.13)
    func testDamagedBodiesAreRefusedWithoutCrashing() {
        let good = body()
        XCTAssertEqual(MessageParts(attributedBody: good)?.files, [0: "file-b", 1: "file-a"])
        XCTAssertEqual(MessageParts(attributedBody: good)?.count, 3)
        for index in good.indices {
            XCTAssertNil(MessageParts(attributedBody: good.prefix(index)))
            for value: UInt8 in [0x00, 0x7F, 0x81, 0x82, 0x84, 0x85, 0x86, 0x92, 0xFF] {
                var damaged = good
                damaged[index] = value
                _ = MessageParts(attributedBody: damaged)
            }
        }
    }

    @available(macOS, deprecated: 10.13)
    func testEffectAndSubject() async throws {
        let f = try fixture(body())
        for (id, effect) in [(2, "com.apple.MobileSMS.expressivesend.invisibleink"), (3, "com.apple.new.Unknown")] {
            try f.insertMessage(rowId: id, guid: "m\(id)", text: "needle", date: Int64(id), isFromMe: true)
            try f.joinChatMessage(chatId: 1, messageId: id)
            try f.execute("UPDATE message SET expressive_send_style_id = '\(effect)', subject = '\(id == 2 ? "Plans" : "")' WHERE ROWID = \(id)")
        }
        let db = f.database()
        let page = try await callTool("get_messages", ["chat_id": "chat1"], database: db)
        let search = try await callTool("search", ["query": "needle"], database: db)
        for (response, key) in [(page, "messages"), (search, "results")] {
            let rows = try decodeJSONArray(response[key])
            let hidden = try XCTUnwrap(rows.first { $0["id"] as? String == "msg_2" })
            XCTAssertEqual(hidden["effect"] as? String, "invisible_ink")
            XCTAssertEqual(hidden["subject"] as? String, "Plans")
            let plain = try XCTUnwrap(rows.first { $0["id"] as? String == "msg_3" })
            XCTAssertNil(plain["effect"])
            XCTAssertNil(plain["subject"])
        }
    }
}
