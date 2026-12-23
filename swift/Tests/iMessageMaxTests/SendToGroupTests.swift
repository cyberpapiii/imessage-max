import MCP
import XCTest
@testable import iMessageMax

/// `send(participants:)`: a group is a destination only when it holds exactly
/// the people named, and only one group and one reading of each name fits.
final class SendToGroupTests: XCTestCase {
    private let sam = "+15550000001"
    private let alex = "+15550000002"
    private let kim = "+15550000003"
    private let samEmail = "sam@example.com"

    /// Chat 1: Sam alone. 2: Sam and Alex. 3: Sam, Alex and Kim.
    private func makeFixture() throws -> ToolTestDatabase {
        let fixture = try ToolTestDatabase(name: "send-group")
        for (id, handle) in [(1, sam), (2, alex), (3, kim), (4, samEmail)] {
            try fixture.insertHandle(rowId: id, handle: handle)
        }
        try fixture.insertChat(rowId: 1, guid: "any;-;sam")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        try fixture.insertChat(rowId: 2, guid: "any;+;pair")
        try fixture.insertChat(rowId: 3, guid: "any;+;trio")
        for (chat, handles) in [(2, [1, 2]), (3, [1, 2, 3])] {
            for handle in handles { try fixture.joinChatHandle(chatId: chat, handleId: handle) }
        }
        return fixture
    }

    private func send(
        _ people: [Value], in fixture: ToolTestDatabase, contacts: [String: String]? = nil, runner: StubScriptRunner
    ) async throws -> [String: Any] {
        let names = contacts ?? [sam: "Sam Lee", samEmail: "Sam Lee", alex: "Alex Roe", kim: "Kim Poe"]
        let tool = SendTool(
            db: fixture.database(), resolver: ContactResolver(seedCache: names), runner: runner,
            verifier: SendVerifier(db: fixture.database(), maxAttempts: 1, pollInterval: .milliseconds(0)))
        let content: [Tool.Content]
        do {
            content = try await tool.execute(args: ["participants": .array(people), "text": "hi"])
        } catch let failure as ToolFailure {
            content = failure.content
        }
        guard case .text(let text, _, _) = content[0] else { throw XCTSkip("no text") }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    func testSendsToTheGroupOfExactlyThesePeople() async throws {
        let runner = StubScriptRunner()
        let reply = try await send(["Alex", "Sam"], in: makeFixture(), runner: runner)
        XCTAssertEqual(runner.invocations, [.textToChat(guid: "any;+;pair", message: "hi")])
        XCTAssertEqual(reply["chat_id"] as? String, "chat2")
        XCTAssertEqual(Set(reply["delivered_to"] as? [String] ?? []), ["Sam Lee", "Alex Roe"])
    }

    func testALargerGroupIsNeverUsedInItsPlace() async throws {
        let runner = StubScriptRunner()
        let reply = try await send(["Alex", "Kim"], in: makeFixture(), runner: runner)
        XCTAssertEqual(reply["status"] as? String, "failed")
        XCTAssertEqual(reply["retry_safe"] as? Bool, true)
        XCTAssertEqual(runner.invocations, [])
    }

    func testAPersonIsFoundUnderAnyOfTheirAddresses() async throws {
        let fixture = try makeFixture()
        try fixture.insertChat(rowId: 4, guid: "any;+;email-pair")
        try fixture.joinChatHandle(chatId: 4, handleId: 4)
        try fixture.joinChatHandle(chatId: 4, handleId: 3)
        let runner = StubScriptRunner()
        _ = try await send([.string(sam), .string(kim)], in: fixture, runner: runner)
        XCTAssertEqual(runner.invocations, [.textToChat(guid: "any;+;email-pair", message: "hi")])
    }

    func testDuplicateGroupsAreListedNewestFirstAndNothingIsSent() async throws {
        let fixture = try makeFixture()
        try fixture.insertChat(rowId: 5, guid: "any;+;pair-2", displayName: "Climbing")
        for handle in [1, 2] { try fixture.joinChatHandle(chatId: 5, handleId: handle) }
        try fixture.insertMessage(rowId: 1, guid: "m1", date: 1_000, isFromMe: false, handleId: 1)
        try fixture.joinChatMessage(chatId: 5, messageId: 1)
        let runner = StubScriptRunner()
        let reply = try await send(["Sam", "Alex"], in: fixture, runner: runner)
        XCTAssertEqual(reply["status"] as? String, "ambiguous")
        XCTAssertEqual(reply["retry_safe"] as? Bool, true)
        let groups = try XCTUnwrap(reply["groups"] as? [[String: Any]])
        XCTAssertEqual(groups.map { $0["chat_id"] as? String }, ["chat5", "chat2"])
        XCTAssertEqual(groups[0]["name"] as? String, "Climbing")
        XCTAssertNotEqual(groups[0]["last_message"] as? String, "never")
        XCTAssertEqual(groups[1]["last_message"] as? String, "never")
        XCTAssertEqual(runner.invocations, [])
    }

    func testANameThatFitsTwoContactsNeverSendsEvenWithOneMatchingGroup() async throws {
        let runner = StubScriptRunner()
        let contacts = [sam: "Sam Lee", "+15550000009": "Sam Hart", alex: "Alex Roe"]
        let reply = try await send(["Sam", "Alex"], in: makeFixture(), contacts: contacts, runner: runner)
        XCTAssertEqual(reply["status"] as? String, "ambiguous")
        XCTAssertEqual((reply["groups"] as? [[String: Any]])?.map { $0["chat_id"] as? String }, ["chat2"])
        XCTAssertEqual(runner.invocations, [])
    }

    func testAnUnclearNameWithNoGroupListsTheContacts() async throws {
        let runner = StubScriptRunner()
        let contacts = [kim: "Sam Lee", "+15550000009": "Sam Hart", alex: "Alex Roe"]
        let reply = try await send(["Sam", "Alex"], in: makeFixture(), contacts: contacts, runner: runner)
        XCTAssertEqual(reply["status"] as? String, "ambiguous")
        let names = (reply["candidates"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["Sam Hart", "Sam Lee"])
        XCTAssertEqual(runner.invocations, [])
    }

    func testAnUnknownNameSendsNothing() async throws {
        let runner = StubScriptRunner()
        let reply = try await send(["Sam", "Nobody"], in: makeFixture(), runner: runner)
        XCTAssertEqual(reply["status"] as? String, "failed")
        XCTAssertTrue((reply["error"] as? String ?? "").contains("Nobody"))
        XCTAssertEqual(runner.invocations, [])
    }

    func testMalformedParticipantsAreRefused() async throws {
        for people: [Value] in [[], ["Sam"], ["Sam", 3], ["Sam", " "]] {
            let runner = StubScriptRunner()
            let reply = try await send(people, in: makeFixture(), runner: runner)
            XCTAssertEqual(reply["status"] as? String, "failed", "\(people)")
            XCTAssertEqual(runner.invocations, [])
        }
    }

    func testOnlyOneKindOfDestinationIsAccepted() async throws {
        let fixture = try makeFixture()
        let runner = StubScriptRunner()
        let tool = SendTool(db: fixture.database(), resolver: ContactResolver(seedCache: [:]), runner: runner)
        do {
            _ = try await tool.execute(args: ["participants": [.string(sam), .string(alex)], "to": .string(sam), "text": "hi"])
            XCTFail("two destinations must be refused")
        } catch is ToolFailure {}
        XCTAssertEqual(runner.invocations, [])
    }
}
