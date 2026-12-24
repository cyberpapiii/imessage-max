import MCP
import XCTest
@testable import iMessageMax

// Produce the two keyed dictionaries used by Messages without private classes.
@objc(IMMaxPreviewTestNode) final class PreviewNode: NSObject, NSCoding {
    var fields: [String: NSObject]
    init(_ fields: [String: NSObject]) { self.fields = fields }
    required init?(coder: NSCoder) { nil }
    func encode(with coder: NSCoder) {
        for (key, value) in fields { coder.encode(value, forKey: key) }
    }
}

final class SharedSearchTests: XCTestCase {
    private func archive(_ title: String = "Violet Terrace", summary: String = "Sunny duplex") throws -> Data {
        let metadata = PreviewNode(["title": title as NSString, "summary": summary as NSString])
        let root = PreviewNode(["richLinkMetadata": metadata, "ignored": "decoy" as NSString])
        return try NSKeyedArchiver.archivedData(withRootObject: root, requiringSecureCoding: false)
    }

    private func fixture() throws -> ToolTestDatabase {
        let f = try directChatFixture()
        try f.execute("""
            ALTER TABLE message ADD COLUMN payload_data BLOB;
            ALTER TABLE message ADD COLUMN destination_caller_id TEXT;
            ALTER TABLE message ADD COLUMN is_audio_message INTEGER DEFAULT 0;
            """)
        try f.insertMessage(rowId: 1, guid: "link", text: "brooklyn", date: 1, isFromMe: false,
                            handleId: 1, balloonBundleId: BalloonBundle.urlPreview)
        try f.joinChatMessage(chatId: 1, messageId: 1)
        try setPreview(archive(), in: f)
        return f
    }

    private func setPreview(_ data: Data, in f: ToolTestDatabase) throws {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try f.execute("UPDATE message SET payload_data=X'\(hex)' WHERE ROWID=1")
    }

    func testCrossFieldSearchAndContains() async throws {
        let f = try fixture()
        let db = f.database()
        let page = try await callTool("search", ["query": "brooklyn violet duplex", "match_all": true], database: db)
        let hit = try XCTUnwrap(decodeJSONArray(page["results"]).first)
        XCTAssertEqual(hit["link_title"] as? String, "Violet Terrace")
        XCTAssertEqual(hit["matched_in"] as? [String], ["link_title", "link_summary"])
        XCTAssertTrue((hit["excerpt"] as? String)?.contains("Violet") == true)
        let body = try await callTool("search", ["query": "brooklyn violet"], database: db)
        XCTAssertNil(try decodeJSONArray(body["results"]).first?["matched_in"])
        let decoy = try await callTool("search", ["query": "decoy"], database: db)
        XCTAssertEqual(decoy["total"] as? Int, 0)
        let history = try await callTool("get_messages", ["chat_id": "chat1", "contains": "sunny duplex"], database: db)
        XCTAssertEqual(try decodeJSONArray(history["messages"]).first?["link_title"] as? String, "Violet Terrace")
        let context = try await callTool("get_context", ["chat_id": "chat1", "contains": "violet"], database: db)
        XCTAssertEqual((context["message"] as? [String: Any])?["link_title"] as? String, "Violet Terrace")
        let chats = try await callTool("find_chat", ["contains_recent": "sunny duplex"], database: db)
        let chat = try XCTUnwrap(decodeJSONArray(chats["chats"]).first)
        let evidence = try XCTUnwrap(chat["match"] as? [String: Any])
        XCTAssertEqual(evidence["message_id"] as? String, "msg_1")
        let message = try XCTUnwrap(decodeJSONArray(history["messages"]).first)
        for result in [message, evidence] {
            XCTAssertEqual(result["matched_in"] as? [String], ["link_summary"])
            XCTAssertTrue((result["excerpt"] as? String)?.lowercased().contains("sunny duplex") == true)
        }
        let anchor = try XCTUnwrap(context["message"] as? [String: Any])
        XCTAssertEqual(anchor["matched_in"] as? [String], ["link_title"])
    }

    func testPreviewHitsReturnTheSentURL() async throws {
        let f = try fixture()
        let url = "https://example.com/Flat%202?ref=One&unit=2#photos"
        try f.execute("UPDATE message SET text='Take a look (\(url)).'")
        let db = f.database()
        let flat = try await callTool("search", ["query": "violet"], database: db)
        XCTAssertEqual(try decodeJSONArray(flat["results"]).first?["link_url"] as? String, url)
        let grouped = try await callTool("search", ["query": "duplex", "format": "grouped_by_chat"], database: db)
        let group = try XCTUnwrap(decodeJSONArray(grouped["chats"]).first)
        XCTAssertEqual(try decodeJSONArray(group["results"]).first?["link_url"] as? String, url)
        let chats = try await callTool("find_chat", ["contains_recent": "duplex"], database: db)
        let chat = try XCTUnwrap(decodeJSONArray(chats["chats"]).first)
        XCTAssertEqual((chat["match"] as? [String: Any])?["link_url"] as? String, url)

        let listed = try await callTool("list_chats", ["recent_messages": 1], database: db)
        let ending = try decodeJSONArray(XCTUnwrap(decodeJSONArray(listed["chats"]).first)["recent_messages"]).first
        XCTAssertEqual(ending?["link_title"] as? String, "Violet Terrace")
        XCTAssertEqual(ending?["text"] as? String, "Take a look ([Link: example.com]).")

        let body = try await callTool("search", ["query": "look"], database: db)
        XCTAssertNil(try decodeJSONArray(body["results"]).first?["link_url"])
        for text in ["missing", "https://example.com/a https://example.com/b"] {
            try f.execute("UPDATE message SET text='\(text)'")
            let result = try await callTool("search", ["query": "violet"], database: db)
            XCTAssertNil(try decodeJSONArray(result["results"]).first?["link_url"])
        }
    }

    func testUnicodeAndHiddenChats() async throws {
        let f = try fixture()
        try setPreview(archive("Café PENTHOUSE 🏠"), in: f)
        let db = f.database()
        for term in ["cafe\u{301}", "penthouse", "🏠"] {
            let r = try await callTool("search", ["query": .string(term)], database: db)
            XCTAssertEqual(r["total"] as? Int, 1)
        }
        try f.execute("UPDATE chat SET is_filtered=1")
        let hidden = try await callTool("search", ["query": "penthouse"], database: db)
        XCTAssertEqual(hidden["filtered_hidden"] as? Int, 1)
        XCTAssertEqual(hidden["total"] as? Int, 0)
    }

    @available(macOS, deprecated: 10.13)
    func testMentionsAndSavedAudio() async throws {
        let f = try fixture()
        for id in 2...5 {
            let audio = id == 2
            let attributes: [NSAttributedString.Key: Any] = audio
                ? [.init("IMAudioTranscription"): "lavender orchard"]
                : [.init("__kIMMentionConfirmedMention"): id == 4 ? "other@example.org" : "ME@example.org"]
            let body = NSArchiver.archivedData(withRootObject: NSAttributedString(string: "hello", attributes: attributes))
            try f.insertMessage(rowId: id, guid: "m\(id)", date: Int64(id), isFromMe: id == 5, attributedBody: body)
            try f.joinChatMessage(chatId: 1, messageId: id)
        }
        try f.execute("UPDATE message SET destination_caller_id='me@example.org',is_audio_message=(ROWID=2)")
        let db = f.database()
        let audio = try await callTool("search", ["query": "orchard"], database: db)
        let hit = try XCTUnwrap(decodeJSONArray(audio["results"]).first)
        XCTAssertEqual(hit["matched_in"] as? [String], ["transcript"])
        XCTAssertTrue((hit["excerpt"] as? String)?.contains("orchard") == true)
        let mentions = try await callTool("search", ["mentions_me": true], database: db)
        XCTAssertEqual(try itemIds(mentions, "results"), ["msg_3"])
        XCTAssertEqual(try decodeJSONArray(mentions["results"]).first?["mentions_me"] as? Bool, true)
    }
}

extension SharedSearchTests {
    func testUntrustedPreviews() throws {
        let good = try archive("Café", summary: "A longer summary")
        XCTAssertEqual(LinkPreview(good)?.title, "Café")
        XCTAssertEqual(try LinkPreview(archive(String(repeating: "a", count: 200)))?.shortTitle?.count, 120)
        XCTAssertNil(LinkPreview(good + Data(count: LinkPreview.maxBytes)))
        for end in 0..<good.count { XCTAssertNil(LinkPreview(good.prefix(end))) }
        for i in good.indices {
            for byte: UInt8 in [0, 0x7f, 0xff] {
                var damaged = good
                damaged[i] = byte
                _ = LinkPreview(damaged)
            }
        }
        let cycle = PreviewNode([:])
        cycle.fields["richLinkMetadata"] = cycle
        defer { cycle.fields.removeAll() }
        let wrong = PreviewNode(["richLinkMetadata": PreviewNode(["title": NSNumber(value: 42)])])
        var deep = PreviewNode(["title": "buried" as NSString])
        for _ in 0..<80 { deep = PreviewNode(["richLinkMetadata": deep]) }
        for node in [cycle, wrong, deep] {
            let data = try NSKeyedArchiver.archivedData(withRootObject: node, requiringSecureCoding: false)
            XCTAssertNil(LinkPreview(data))
        }
    }

    func testGroupedFuzzyAndRetractedPreview() async throws {
        let f = try fixture()
        let db = f.database()
        let page = try await callTool("search", ["query": "duplx", "fuzzy": true, "format": "grouped_by_chat"], database: db)
        let group = try XCTUnwrap(decodeJSONArray(page["chats"]).first)
        let sample = try XCTUnwrap(decodeJSONArray(group["results"]).first)
        XCTAssertEqual(sample["matched_in"] as? [String], ["link_summary"])
        XCTAssertEqual(sample["link_title"] as? String, "Violet Terrace")
        let unread = try await callTool("get_unread", ["since": "all", "format": "messages"], database: db)
        XCTAssertEqual(try decodeJSONArray(unread["messages"]).first?["link_title"] as? String, "Violet Terrace")
        try f.execute("UPDATE message SET date_retracted=2, text=NULL")
        let removed = try await callTool("search", ["query": "violet"], database: db)
        XCTAssertEqual(removed["total"] as? Int, 0)
        let history = try await callTool("get_messages", ["chat_id": "chat1"], database: db)
        XCTAssertNil(try decodeJSONArray(history["messages"]).first?["link_title"])
    }
}
