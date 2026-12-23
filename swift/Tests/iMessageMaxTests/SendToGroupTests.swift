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
        _ people: [Value], in fixture: ToolTestDatabase, contacts: [String: String]? = nil, runner: StubScriptRunner,
        starter: StubGroupStarter? = nil, extra: [String: Value] = [:]
    ) async throws -> [String: Any] {
        let names = contacts ?? [sam: "Sam Lee", samEmail: "Sam Lee", alex: "Alex Roe", kim: "Kim Poe"]
        let tool = SendTool(
            db: fixture.database(), resolver: ContactResolver(seedCache: names), runner: runner, groupStarter: starter,
            verifier: SendVerifier(db: fixture.database(), maxAttempts: 1, pollInterval: .milliseconds(0)))
        let content: [Tool.Content]
        do {
            content = try await tool.execute(args: ["participants": .array(people), "text": "hi"].merging(extra) { $1 })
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

    // MARK: - Starting a new group

    private let startNew: [String: Value] = ["start_new_group": true]

    /// Writes what Messages would: the new group and its message.
    private func starter(_ fixture: ToolTestDatabase, joins: [Int] = [1, 3], error: Int = 0) -> StubGroupStarter {
        StubGroupStarter {
            try fixture.insertChat(rowId: 40, guid: "any;+;new")
            for handle in joins { try fixture.joinChatHandle(chatId: 40, handleId: handle) }
            try fixture.insertMessage(rowId: 90, guid: "new-1", text: "hi", date: 9_000, isFromMe: true, error: error)
            try fixture.joinChatMessage(chatId: 40, messageId: 90)
            return .success(())
        }
    }

    func testANewGroupStartsOnlyWhenAsked() async throws {
        let fixture = try makeFixture()
        let starter = starter(fixture)
        let runner = StubScriptRunner()
        let refused = try await send(["Alex", "Kim"], in: fixture, runner: runner, starter: starter)
        XCTAssertEqual(refused["status"] as? String, "failed")
        XCTAssertTrue((refused["error"] as? String ?? "").contains("start_new_group"))
        XCTAssertEqual(starter.started, [])
        let unclear = try await send(["Alex", "Kim"], in: fixture, runner: runner, starter: starter, extra: ["start_new_group": "yes"])
        XCTAssertEqual(unclear["status"] as? String, "failed")
        XCTAssertEqual(starter.started, [])
    }

    func testANewGroupIsConfirmedFromChatDb() async throws {
        let fixture = try makeFixture()
        let starter = starter(fixture)
        let runner = StubScriptRunner()
        let reply = try await send([.string(sam), "Kim"], in: fixture, runner: runner, starter: starter, extra: startNew)
        XCTAssertEqual(starter.started, [[sam, kim]])
        XCTAssertEqual(reply["status"] as? String, "confirmed")
        XCTAssertEqual(reply["chat_id"] as? String, "chat40")
        XCTAssertEqual(reply["delivered_to"] as? [String], ["Sam Lee", "Kim Poe"])
        XCTAssertEqual(reply["retry_safe"] as? Bool, false)
        XCTAssertEqual(runner.invocations, [])
    }

    func testAnExistingGroupIsUsedInsteadOfANewOne() async throws {
        let fixture = try makeFixture()
        let starter = starter(fixture)
        let runner = StubScriptRunner()
        _ = try await send(["Sam", "Alex"], in: fixture, runner: runner, starter: starter, extra: startNew)
        XCTAssertEqual(starter.started, [])
        XCTAssertEqual(runner.invocations, [.textToChat(guid: "any;+;pair", message: "hi")])
    }

    /// Sam has a number and an email, so the name alone does not say which.
    func testANewGroupNeedsOneAddressForEachPerson() async throws {
        let fixture = try makeFixture()
        let starter = starter(fixture)
        let reply = try await send(["Sam", "Kim"], in: fixture, runner: StubScriptRunner(), starter: starter, extra: startNew)
        XCTAssertEqual(reply["status"] as? String, "ambiguous")
        XCTAssertEqual((reply["candidates"] as? [[String: Any]])?.count, 2)
        let twice = try await send(["Kim", .string(kim)], in: fixture, runner: StubScriptRunner(), starter: starter, extra: startNew)
        XCTAssertEqual(twice["status"] as? String, "failed")
        let stranger = try await send(
            ["Zo", "Kim"], in: fixture, contacts: ["+15550000077": "Zoe Hart", kim: "Kim Poe"], runner: StubScriptRunner(),
            starter: starter, extra: startNew)
        XCTAssertEqual(stranger["status"] as? String, "ambiguous", "part of a name must not add someone new")
        XCTAssertEqual(starter.started, [])
    }

    func testANewGroupTakesNoFiles() async throws {
        let fixture = try makeFixture()
        let starter = starter(fixture)
        let reply = try await send(
            [.string(sam), "Kim"], in: fixture, runner: StubScriptRunner(), starter: starter,
            extra: ["start_new_group": true, "file_paths": ["/tmp/a.jpg"]])
        XCTAssertEqual(reply["status"] as? String, "failed")
        XCTAssertEqual(reply["retry_safe"] as? Bool, true)
        XCTAssertEqual(starter.started, [])
    }

    func testAFailureBeforeReturnIsSafeToRetryAndOneAfterItIsNot() async throws {
        for (problem, disposition, status, retry) in [
            (GroupStartProblem.messagesInUse, DeliveryDisposition.notStarted, "failed", true),
            (.notAcknowledged, .mayHaveCompleted, "uncertain", false),
        ] {
            let starter = StubGroupStarter { .failure(SendFailure(.groupNotStarted(problem), disposition: disposition)) }
            let reply = try await send(
                [.string(sam), "Kim"], in: makeFixture(), runner: StubScriptRunner(), starter: starter, extra: startNew)
            XCTAssertEqual(reply["status"] as? String, status)
            XCTAssertEqual(reply["retry_safe"] as? Bool, retry)
            XCTAssertEqual(reply["error"] as? String, problem.message)
        }
    }

    func testAMessageThatReachedFewerPeopleIsAMismatch() async throws {
        let fixture = try makeFixture()
        let reply = try await send(
            [.string(sam), .string(alex), .string(kim), "+15550000088"], in: fixture, runner: StubScriptRunner(),
            starter: starter(fixture, joins: [1, 3]), extra: startNew)
        XCTAssertEqual(reply["status"] as? String, "mismatch")
        XCTAssertEqual(reply["actual_chat_id"] as? String, "chat40")
    }

    /// "Not delivered" invites a resend, so a failure stands only when no
    /// delivered copy follows it.
    func testADeliveredCopyAfterAFailedOneConfirms() async throws {
        let fixture = try makeFixture()
        let failing = starter(fixture, error: 4)
        let both = StubGroupStarter {
            _ = try failing.write()
            try fixture.insertMessage(rowId: 91, guid: "new-2", text: "hi", date: 9_001, isFromMe: true)
            try fixture.joinChatMessage(chatId: 40, messageId: 91)
            return .success(())
        }
        let reply = try await send([.string(sam), "Kim"], in: fixture, runner: StubScriptRunner(), starter: both, extra: startNew)
        XCTAssertEqual(reply["status"] as? String, "confirmed")
        XCTAssertEqual(reply["verified_message_guid"] as? String, "new-2")
    }

    func testAnUndeliveredNewGroupNamesItsChat() async throws {
        let fixture = try makeFixture()
        let reply = try await send(
            [.string(sam), "Kim"], in: fixture, runner: StubScriptRunner(), starter: starter(fixture, error: 4), extra: startNew)
        XCTAssertEqual(reply["status"] as? String, "failed_delivery")
        XCTAssertEqual(reply["chat_id"] as? String, "chat40")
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

/// `result` runs once, before the test reads anything it wrote.
final class StubGroupStarter: GroupStarting, @unchecked Sendable {
    private let calls = Box<[[String]]>([])
    private let result: () throws -> Result<Void, SendFailure>
    var started: [[String]] { calls.current }

    init(_ result: @escaping () throws -> Result<Void, SendFailure>) { self.result = result }

    func write() throws -> Result<Void, SendFailure> { try result() }

    func start(
        handles: [String], text: String, isRecorded: @escaping @Sendable () -> Bool
    ) async -> Result<Void, SendFailure> {
        calls.update { $0.append(handles) }
        do { return try result() } catch {
            XCTFail("\(error)")
            return .success(())
        }
    }
}
