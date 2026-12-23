import MCP
import XCTest
@testable import iMessageMax

/// Send, find_contact, find_chat and the person filters must read one string
/// as the same person.
final class PersonLookupTests: XCTestCase {
    func testAHyphenatedNameFindsItsContactEverywhere() async throws {
        let fixture = try directChat(with: "+15550000001")
        let resolver = ContactResolver(seedCache: ["+15550000001": "Mary-Jane Watson"])
        for name in ["Mary-Jane Watson", "mary-jane", "Mary Jane Watson"] {
            try await assertEveryToolFindsChat1(name, fixture: fixture, resolver: resolver)
        }
    }

    func testANineDigitNationalNumberIsANumberEverywhere() async throws {
        let fixture = try directChat(with: "+34612345678")
        let resolver = ContactResolver(seedCache: ["+34612345678": "Lucia Vega"], region: "ES")
        try await assertEveryToolFindsChat1("612 345 678", fixture: fixture, resolver: resolver, byName: false)
    }

    func testANumberWithAnExtensionIsANumberEverywhere() async throws {
        let fixture = try directChat(with: "+15551234567")
        let resolver = ContactResolver(seedCache: ["+15551234567": "Front Desk"], region: "US")
        for number in ["(555) 123-4567 x12", "555-123-4567 ext. 12", "555-123-4567,,12"] {
            try await assertEveryToolFindsChat1(number, fixture: fixture, resolver: resolver, byName: false)
        }
    }

    func testAnEmailMatchesTheHandleInAnyCaseEverywhere() async throws {
        let fixture = try directChat(with: "Zed@Example.com")
        let resolver = ContactResolver(seedCache: ["zed@example.com": "Zed Jones"])
        try await assertEveryToolFindsChat1("zed@example.com", fixture: fixture, resolver: resolver, byName: false)
        try await assertEveryToolFindsChat1("Zed Jones", fixture: fixture, resolver: resolver)
    }

    func testReadsANumberOnlyWhenTheTextIsOneNumber() {
        let cases: [(String?, String, PersonReference)] = [
            ("US", "(555) 123-4567", .number("+15551234567")),
            ("US", "555.123.4567 #12", .number("+15551234567")),
            ("US", "\u{202A}+1 (555) 123\u{2011}4567\u{202C}", .number("+15551234567")),
            ("DE", "030/1234567-89", .number("+4930123456789")),
            ("ES", "612 345 678", .number("+34612345678")),
            ("US", "+55555", .number("+55555")),
            ("US", "55555", .unreadableNumber("55555")),
            ("US", "555123456", .unreadableNumber("555123456")),
            ("US", "123-4567", .unreadableNumber("123-4567")),
            ("US", "+15551234567 x Bob", .unreadableNumber("+15551234567 x Bob")),
            ("US", "+" + String(repeating: "5", count: 16), .unreadableNumber("+" + String(repeating: "5", count: 16))),
            ("US", " Pat@Example.com ", .email("pat@example.com")),
            ("US", "5555", .name("5555")),
            ("US", "555-1234/555-1235", .name("555-1234/555-1235")),
            ("US", "555-1234\n555-1235", .name("555-1234\n555-1235")),
            ("US", "call 5551234567 now", .name("call 5551234567 now")),
            ("US", "5551234567 x12 Bob", .name("5551234567 x12 Bob")),
            ("US", "1-800-FLOWERS", .name("1-800-FLOWERS")),
            ("ES", "612345 x12", .name("612345 x12")),
        ]
        for (region, text, expected) in cases {
            XCTAssertEqual(PersonReference(text, region: region), expected, "\(region ?? "nil") \(text)")
        }
    }

    /// Without words to match, every contact would.
    func testPunctuationAloneMatchesNoContact() async {
        let resolver = ContactResolver(seedCache: ["+15550000001": "Jo Smith"])
        for query in ["--", " - ", "j-"] {
            let matches = await resolver.searchByName(query)
            XCTAssertTrue(matches.isEmpty, query)
        }
    }

    /// Reading only the first of two numbers would send to one person and
    /// drop the other.
    func testTextThatIsNotOneNumberIsNeverSentToANumber() async throws {
        let fixture = try directChat(with: "+15551234567")
        let resolver = SendResolver(
            db: fixture.database(), resolver: ContactResolver(seedCache: [:], region: "US"))
        for text in [
            "+15551234567, +15559990000", "5551234567, 5559990000", "5551234567;5559990000",
            "5551234567 x Bob", "5551234567 Bob", "+15551234567 x Bob", "Bob 5551234567", "555123456", "🎉5551234567",
        ] {
            guard case .failure = await resolver.resolve(.recipient(text)) else {
                XCTFail("\(text) must not resolve to a destination")
                continue
            }
        }
    }

    /// chat.db can hold one email in two spellings. find_contact promises the
    /// chat that send would use.
    func testSendAndFindContactChooseTheSameSpellingOfAnEmail() async throws {
        let fixture = try directChat(with: "Zed@example.com")
        try fixture.insertHandle(rowId: 2, handle: "zed@example.com")
        try fixture.insertChat(rowId: 2, guid: "iMessage;-;zed@example.com")
        try fixture.joinChatHandle(chatId: 2, handleId: 2)
        try fixture.insertMessage(rowId: 2, guid: "newer", text: "hi", date: 2_000, isFromMe: false, handleId: 2)
        try fixture.joinChatMessage(chatId: 2, messageId: 2)
        let contacts = ContactResolver(seedCache: ["zed@example.com": "Zed Jones"])

        let found = try await callTool(
            "find_contact", ["query": "Zed"], database: fixture.database(), resolver: contacts)
        let handles = try decodeJSONArray(decodeJSONArray(found["contacts"]).first?["handles"])
        XCTAssertEqual(handles.first?["chat_id"] as? String, "chat2")

        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        guard case .success(let target) = await resolver.resolve(.recipient("zed@example.com")) else {
            return XCTFail("an email is an exact destination")
        }
        XCTAssertEqual(target.chat?.id, "chat2")
    }

    private func directChat(with handle: String) throws -> ToolTestDatabase {
        let fixture = try ToolTestDatabase(name: "person-lookup")
        try fixture.insertHandle(rowId: 1, handle: handle)
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;\(handle)")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        try fixture.insertMessage(rowId: 1, guid: "m1", text: "zebra", date: 1_000, isFromMe: false, handleId: 1)
        try fixture.joinChatMessage(chatId: 1, messageId: 1)
        return fixture
    }

    /// `byName` also asks find_chat's `name`, which reads names only.
    private func assertEveryToolFindsChat1(
        _ person: String, fixture: ToolTestDatabase, resolver: ContactResolver, byName: Bool = true,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let db = fixture.database()
        if case .success(let target) = await SendResolver(db: db, resolver: resolver).resolve(.recipient(person)) {
            XCTAssertEqual(target.chat?.id, "chat1", "send to \(person)", file: file, line: line)
        } else {
            XCTFail("send does not find \(person)", file: file, line: line)
        }

        let contact = try await callTool("find_contact", ["query": .string(person)], database: db, resolver: resolver)
        let handles = try decodeJSONArray(decodeJSONArray(contact["contacts"]).first?["handles"] ?? [])
        XCTAssertEqual(handles.first?["chat_id"] as? String, "chat1", "find_contact \(person)", file: file, line: line)

        let since = try await callTool(
            "get_messages", ["chat_id": "chat1", "from_person": .string(person)], database: db, resolver: resolver)
        XCTAssertEqual(try decodeJSONArray(since["messages"]).count, 1, "from_person \(person)", file: file, line: line)

        let participants = try await callTool(
            "find_chat", ["participants": [.string(person)]], database: db, resolver: resolver)
        XCTAssertEqual(
            try decodeJSONArray(participants["chats"]).first?["id"] as? String, "chat1",
            "participants \(person)", file: file, line: line)

        guard byName else { return }
        let named = try await callTool("find_chat", ["name": .string(person)], database: db, resolver: resolver)
        XCTAssertEqual(
            try decodeJSONArray(named["chats"]).first?["id"] as? String, "chat1",
            "find_chat \(person)", file: file, line: line)
    }
}
