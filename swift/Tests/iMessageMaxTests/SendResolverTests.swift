import Contacts
import XCTest
@testable import iMessageMax

final class SendResolverTests: XCTestCase {
    func testResolveChatIdReturnsExactChatTarget() async throws {
        let fixture = try makeResolverFixture()

        let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))
        let result = await resolver.resolve(.chatId("chat10"))

        switch result {
        case .failure(let message):
            XCTFail("Unexpected failure: \(message)")
        case .ambiguous:
            XCTFail("Unexpected ambiguity")
        case .success(let resolved):
            guard case .chat(let guid, let chatId) = resolved.target else {
                return XCTFail("Expected exact chat target")
            }
            XCTAssertEqual(guid, "any;+;chat-test-guid")
            XCTAssertEqual(chatId, 10)
            XCTAssertEqual(Set(resolved.deliveredTo), Set(["+1 (555) 555-0123", "+1 (555) 555-0124"]))
        }
    }

    func testResolvePhoneNumberTargetsItsDirectChat() async throws {
        let fixture = try makeResolverFixture()

        let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))
        let result = await resolver.resolve(.recipient("+15555550123"))

        switch result {
        case .failure(let message):
            XCTFail("Unexpected failure: \(message)")
        case .ambiguous:
            XCTFail("Unexpected ambiguity")
        case .success(let resolved):
            guard case .chat(let guid, let chatId) = resolved.target else {
                return XCTFail("Expected the DM as the target")
            }
            XCTAssertEqual(guid, "any;-;+15555550123")
            XCTAssertEqual(resolved.recipientHandle, "+15555550123")
            XCTAssertEqual(chatId, 11)
            XCTAssertEqual(resolved.deliveredTo, ["+1 (555) 555-0123"])
        }
    }

    func testResolveNameSingleMatchTargetsItsDirectChat() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550123": "Nick Jones"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        let result = await resolver.resolve(.recipient("Nick"))

        switch result {
        case .failure(let message):
            XCTFail("Unexpected failure: \(message)")
        case .ambiguous:
            XCTFail("Unexpected ambiguity")
        case .success(let resolved):
            guard case .chat(let guid, let chatId) = resolved.target else {
                return XCTFail("Expected the DM as the target")
            }
            XCTAssertEqual(guid, "any;-;+15555550123")
            XCTAssertEqual(resolved.recipientHandle, "+15555550123")
            XCTAssertEqual(chatId, 11)
            XCTAssertEqual(resolved.deliveredTo, ["Nick Jones"])
        }
    }

    func testResolveNameMultiMatchReturnsAmbiguousSortedByRecency() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: [
            "+15555550123": "Nick Jones",
            "+15555550124": "Andrew Jones",
        ])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        let result = await resolver.resolve(.recipient("Jones"))

        switch result {
        case .failure(let message):
            XCTFail("Unexpected failure: \(message)")
        case .success:
            XCTFail("Unexpected success")
        case .ambiguous(_, .partialNameNewHandle):
            XCTFail("Unexpected partial-name refusal")
        case .ambiguous(let candidates, .multipleMatches):
            XCTAssertEqual(candidates.count, 2)
            XCTAssertEqual(candidates[0].handle, "+15555550123")
            XCTAssertEqual(candidates[1].handle, "+15555550124")
            XCTAssertEqual(candidates[1].lastContact, "never")
        }
    }

    func testNameMatchWithHandleMissingFromMessagesStartsAConversation() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550199": "Zed Stranger"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)

        guard case .success(let resolved) = await resolver.resolve(.recipient("zed stranger")) else {
            return XCTFail("the full name of the one matching contact is an exact destination")
        }
        XCTAssertEqual(resolved.target, .participant(handle: "+15555550199", chatId: nil))
        XCTAssertEqual(resolved.recipientHandle, "+15555550199")
        XCTAssertEqual(resolved.deliveredTo, ["Zed Stranger"])
        XCTAssertTrue(resolved.handleIsNew)
    }

    func testPartialNameNeverStartsAFirstConversation() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550199": "Zed Stranger"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)

        guard case .ambiguous(let candidates, .partialNameNewHandle) = await resolver.resolve(.recipient("Zed")) else {
            return XCTFail("a prefix of a never-messaged contact's name must not send")
        }
        XCTAssertEqual(candidates.map(\.handle), ["+15555550199"])
    }

    func testFullNameMatchIgnoresCaseSpacingAndHyphens() async throws {
        let fixture = try makeResolverFixture()
        let contacts = ContactResolver(seedCache: ["+15555550199": "Mary-Jane Watson", "sam@example.com": "Samira"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        guard case .success(let target) = await resolver.resolve(.recipient("  Mary   Jane WATSON ")) else {
            return XCTFail("A complete name should resolve despite formatting differences")
        }
        XCTAssertEqual(target.recipientHandle, "+15555550199")
        guard case .ambiguous(_, .partialNameNewHandle) = await resolver.resolve(.recipient("Sam")) else {
            return XCTFail("A prefix must not start a new conversation")
        }
    }

    func testMixedCaseEmailHistoryRanksAmbiguousContacts() async throws {
        let fixture = try makeResolverFixture()
        try fixture.insertHandle(rowId: 3, handle: "Zed@Example.com")
        try fixture.insertMessage(rowId: 2, guid: "email", date: 2000, isFromMe: false, handleId: 3)
        let contacts = ContactResolver(seedCache: ["zed@example.com": "Zed Jones", "+15555550123": "Nick Jones"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        guard case .ambiguous(let candidates, .multipleMatches) = await resolver.resolve(.recipient("Jones")) else {
            return XCTFail("Recency should never resolve an ambiguous name")
        }
        XCTAssertEqual(candidates.map(\.handle), ["zed@example.com", "+15555550123"])
    }

    func testOneContactWithTwoHandlesIsAmbiguous() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550199": "Zed Stranger", "zed@example.com": "Zed Stranger"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)

        guard case .ambiguous(let candidates, .multipleMatches) = await resolver.resolve(.recipient("Zed")) else {
            return XCTFail("two handles of one contact must not be chosen between")
        }
        XCTAssertEqual(Set(candidates.map(\.handle)), ["+15555550199", "zed@example.com"])
    }

    func testNumberAndEmailMissingFromMessagesStartAConversation() async throws {
        let fixture = try makeResolverFixture()
        let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))

        for (destination, handle) in [("555-555-0199", "+15555550199"), ("+44 7911 123456", "+447911123456"), (" Pat@Example.com", "pat@example.com")] {
            guard case .success(let resolved) = await resolver.resolve(.recipient(destination)) else {
                XCTFail("\(destination) should resolve to a new conversation")
                continue
            }
            XCTAssertEqual(resolved.target, .participant(handle: handle, chatId: nil), destination)
            XCTAssertEqual(resolved.recipientHandle, handle, destination)
            XCTAssertTrue(resolved.handleIsNew, destination)
        }
    }

    func testKnownHandleIsNotNew() async throws {
        let fixture = try makeResolverFixture()
        let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: ["+15555550123": "Nick Jones"]))

        for destination in ["+15555550123", "Nick"] {
            guard case .success(let resolved) = await resolver.resolve(.recipient(destination)) else {
                XCTFail("\(destination) should resolve")
                continue
            }
            XCTAssertFalse(resolved.handleIsNew, destination)
        }
    }

    /// Finding #7: an Indian contact saved as "98765 43210" used to become
    /// +19876543210. When that stranger's number was in chat.db, a send by
    /// name went straight to them.
    func testNonUSContactNeverResolvesToAPlusOneStranger() async throws {
        let fixture = try ToolTestDatabase(name: "send-region-stranger")
        try fixture.insertHandle(rowId: 1, handle: "+19876543210")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;+19876543210")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)

        let priya = CNMutableContact()
        priya.givenName = "Priya"
        priya.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "98765 43210"))]
        let names = ContactResolver.names(from: [priya], region: "IN")
        XCTAssertEqual(names, ["+919876543210": "Priya"])

        let resolver = SendResolver(
            db: fixture.database(),
            resolver: ContactResolver(seedCache: names, region: "IN")
        )
        guard case .success(let resolved) = await resolver.resolve(.recipient("Priya")) else {
            return XCTFail("Priya's one number is an exact destination")
        }
        XCTAssertEqual(resolved.target, .participant(handle: "+919876543210", chatId: nil),
                       "the send must start a conversation with Priya's real number, never use the +1 stranger's chat")
    }

    func testRegionalNumberAndNameResolveToTheMessagesHandle() async throws {
        let fixture = try ToolTestDatabase(name: "send-region-gb")
        try fixture.insertHandle(rowId: 1, handle: "+447911123456")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;+447911123456")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)

        let olivia = CNMutableContact()
        olivia.givenName = "Olivia"
        olivia.familyName = "Hart"
        olivia.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "07911 123456"))]
        let contacts = ContactResolver(seedCache: ContactResolver.names(from: [olivia], region: "GB"), region: "GB")
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)

        for destination in ["Olivia", "07911 123456", "+44 (0)7911 123456"] {
            guard case .success(let resolved) = await resolver.resolve(.recipient(destination)) else {
                XCTFail("\(destination) should resolve")
                continue
            }
            XCTAssertEqual(resolved.target, .chat(guid: "iMessage;-;+447911123456", chatId: 1), destination)
            XCTAssertEqual(resolved.recipientHandle, "+447911123456", destination)
            XCTAssertEqual(resolved.deliveredTo, ["Olivia Hart"], destination)
        }
    }

    func testOrganizationOnlyContactResolves() async throws {
        let fixture = try makeResolverFixture()

        let acme = CNMutableContact()
        acme.contactType = .organization
        acme.organizationName = "Acme Plumbing"
        acme.phoneNumbers = [CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "(555) 555-0123"))]
        let contacts = ContactResolver(seedCache: ContactResolver.names(from: [acme], region: "US"))
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)

        guard case .success(let resolved) = await resolver.resolve(.recipient("Acme")) else {
            return XCTFail("an organization-only contact should resolve by its company name")
        }
        XCTAssertEqual(resolved.target, .chat(guid: "any;-;+15555550123", chatId: 11))
        XCTAssertEqual(resolved.deliveredTo, ["Acme Plumbing"])
    }

    func testEmailNameMatchUsesTheMessagesHandleSpelling() async throws {
        let fixture = try ToolTestDatabase(name: "send-email-case")
        try fixture.insertHandle(rowId: 1, handle: "Nick@Example.com")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;Nick@Example.com")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)

        let contacts = ContactResolver(seedCache: ["nick@example.com": "Nick Mail"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        guard case .success(let resolved) = await resolver.resolve(.recipient("Nick")) else {
            return XCTFail("an email handle in chat.db should resolve whatever its case")
        }
        XCTAssertEqual(resolved.target, .chat(guid: "iMessage;-;Nick@Example.com", chatId: 1))
        XCTAssertEqual(resolved.recipientHandle, "Nick@Example.com")
    }

    func testResolveShortNumericDestinationFallsThroughToContactLookup() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550123": "Nick Jones"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        let result = await resolver.resolve(.recipient("55555"))

        guard case .failure(let message) = result else {
            return XCTFail("Expected failure for unmatched short code")
        }
        XCTAssertFalse(
            message.contains("Invalid phone number format"),
            "A short numeric destination should not fail as a phone number parse: \(message)"
        )
        XCTAssertEqual(message, "No contact found matching '55555'")
    }

    func testResolvePlusPrefixedShortCodeStaysOnPhonePath() async throws {
        let fixture = try makeResolverFixture()

        let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))
        let result = await resolver.resolve(.recipient("+55555"))

        guard case .failure(let message) = result else {
            return XCTFail("Expected failure for + prefixed short code")
        }
        XCTAssertEqual(message, "No conversation found with +55555")
    }

    func testResolveDigitOnlyContactName() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550123": "55555"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        let result = await resolver.resolve(.recipient("55555"))

        switch result {
        case .failure(let message):
            XCTFail("Unexpected failure: \(message)")
        case .ambiguous:
            XCTFail("Unexpected ambiguity")
        case .success(let resolved):
            guard case .chat(let guid, let chatId) = resolved.target else {
                return XCTFail("Expected the DM as the target")
            }
            XCTAssertEqual(guid, "any;-;+15555550123")
            XCTAssertEqual(resolved.recipientHandle, "+15555550123")
            XCTAssertEqual(chatId, 11)
            XCTAssertEqual(resolved.deliveredTo, ["55555"])
        }
    }

    func testResolveNameNoMatchFails() async throws {
        let fixture = try makeResolverFixture()

        let contacts = ContactResolver(seedCache: ["+15555550123": "Nick Jones"])
        let resolver = SendResolver(db: fixture.database(), resolver: contacts)
        let result = await resolver.resolve(.recipient("Zelda"))

        guard case .failure(let message) = result else {
            return XCTFail("Expected failure for unmatched name")
        }
        XCTAssertEqual(message, "No contact found matching 'Zelda'")

        let denied = SendResolver(
            db: fixture.database(),
            resolver: ContactResolver(seedCache: [:], authorization: (false, "denied"))
        )
        guard case .failure(let deniedMessage) = await denied.resolve(.recipient("Zelda")) else {
            return XCTFail("Expected failure without Contacts access")
        }
        XCTAssertEqual(deniedMessage, "Cannot search by name without contacts access")
    }

    func testNameResolutionQueryCountDoesNotGrowWithCandidates() async throws {
        func queries(candidates: Int) async throws -> Int {
            let fixture = try ToolTestDatabase(name: "send-jo")
            var seed: [String: String] = [:]
            for index in 0..<candidates {
                let handle = "+1555100000\(index)"
                seed[handle] = "Jo \(index)"
                try fixture.insertHandle(rowId: index + 1, handle: handle)
                try fixture.insertMessage(
                    rowId: index + 1,
                    guid: "jo-msg-\(index)",
                    text: "hi",
                    date: Int64(index + 1) * 1_000,
                    isFromMe: false,
                    handleId: index + 1
                )
            }
            let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: seed))
            return await countQueries {
                guard case .ambiguous(let found, .multipleMatches) = await resolver.resolve(.recipient("Jo")) else {
                    return XCTFail("Expected ambiguous name resolution")
                }
                XCTAssertEqual(found.count, candidates)
            }
        }
        let few = try await queries(candidates: 2)
        let many = try await queries(candidates: 8)
        XCTAssertGreaterThan(few, 0)
        XCTAssertEqual(many, few, "send-by-name ran \(many) queries for 8 candidates, \(few) for 2")
    }

    func testShortCodeResolvesToItsHandle() async throws {
        let fixture = try ToolTestDatabase(name: "send-short-code")
        try fixture.insertHandle(rowId: 9, handle: "12345", service: "SMS")
        try fixture.insertChat(rowId: 9, guid: "SMS;-;12345")
        try fixture.joinChatHandle(chatId: 9, handleId: 9)

        let resolver = SendResolver(db: fixture.database(), resolver: ContactResolver(seedCache: [:]))
        guard case .success(let resolved) = await resolver.resolve(.recipient("12345")) else {
            return XCTFail("a short code with a conversation should resolve")
        }
        XCTAssertEqual(resolved.target, .chat(guid: "SMS;-;12345", chatId: 9))
    }

    func testChatNameMatchesAcrossEntryPoints() async throws {
        let fixture = try ToolTestDatabase(name: "send-chat-name")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;+15550000001")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        let resolver = SendResolver(db: fixture.database(), resolver: makeSeededResolver())

        guard case .success(let byRecipient) = await resolver.resolve(.recipient("+15550000001")),
              case .success(let byChatId) = await resolver.resolve(.chatId("chat1")) else {
            return XCTFail("both entry points should resolve")
        }
        for resolved in [byRecipient, byChatId] {
            XCTAssertEqual(resolved.chat?.id, "chat1")
            XCTAssertEqual(resolved.chat?.name, "Alice Smith")
        }
    }

    func testNamedChatKeepsItsNameViaRecipient() async throws {
        let fixture = try ToolTestDatabase(name: "send-named-chat")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertChat(rowId: 1, guid: "iMessage;-;named", displayName: "  Alice Work  ")
        try fixture.joinChatHandle(chatId: 1, handleId: 1)
        let resolver = SendResolver(db: fixture.database(), resolver: makeSeededResolver())

        guard case .success(let resolved) = await resolver.resolve(.recipient("+15550000001")) else {
            return XCTFail("should resolve")
        }
        XCTAssertEqual(resolved.chat?.name, "Alice Work")
    }

    // MARK: 088 #16: a `to:` send goes through the person's real DM

    /// The only DM is SMS. A participant send would go over iMessage into
    /// another chat, and verifying the SMS chat reported a false mismatch.
    func testSMSOnlyDMIsTheTarget() async throws {
        let fixture = try ToolTestDatabase(name: "send-sms-dm")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001", service: "SMS")
        try fixture.insertChat(rowId: 4, guid: "SMS;-;+15550000001", serviceName: "SMS")
        try fixture.joinChatHandle(chatId: 4, handleId: 1)
        let resolver = SendResolver(db: fixture.database(), resolver: makeSeededResolver())

        guard case .success(let resolved) = await resolver.resolve(.recipient("+15550000001")) else {
            return XCTFail("should resolve")
        }
        XCTAssertEqual(resolved.target, .chat(guid: "SMS;-;+15550000001", chatId: 4))
        XCTAssertEqual(resolved.chat?.id, "chat4")
        XCTAssertEqual(resolved.recipientHandle, "+15550000001")
    }

    /// iMessage and SMS DMs with one person: the one with the newest message
    /// wins, not the highest ROWID.
    func testDuplicateDMsPickTheOneWithTheNewestMessage() async throws {
        let fixture = try ToolTestDatabase(name: "send-duplicate-dm")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertHandle(rowId: 2, handle: "+15550000001", service: "SMS")
        try fixture.insertChat(rowId: 5, guid: "SMS;-;+15550000001", serviceName: "SMS")
        try fixture.joinChatHandle(chatId: 5, handleId: 2)
        try fixture.insertChat(rowId: 9, guid: "iMessage;-;+15550000001")
        try fixture.joinChatHandle(chatId: 9, handleId: 1)
        try fixture.insertMessage(rowId: 1, guid: "old-imessage", text: "old", date: 1_000, isFromMe: false, handleId: 1)
        try fixture.joinChatMessage(chatId: 9, messageId: 1)
        try fixture.insertMessage(rowId: 2, guid: "new-sms", text: "new", date: 9_000, isFromMe: false, handleId: 2)
        try fixture.joinChatMessage(chatId: 5, messageId: 2)
        let resolver = SendResolver(db: fixture.database(), resolver: makeSeededResolver())

        guard case .success(let resolved) = await resolver.resolve(.recipient("+15550000001")) else {
            return XCTFail("should resolve")
        }
        XCTAssertEqual(resolved.target, .chat(guid: "SMS;-;+15550000001", chatId: 5))
        XCTAssertEqual(resolved.chat?.id, "chat5")
    }

    /// A group everyone else left has one participant but is not the DM. With
    /// no DM, the send goes through the iMessage participant and names no chat.
    func testDegenerateGroupIsNeverTheDM() async throws {
        let fixture = try ToolTestDatabase(name: "send-degenerate-group")
        try fixture.insertHandle(rowId: 1, handle: "+15550000001")
        try fixture.insertChat(rowId: 3, guid: "iMessage;+;chat-left-behind", displayName: "Old Trip")
        try fixture.joinChatHandle(chatId: 3, handleId: 1)
        let resolver = SendResolver(db: fixture.database(), resolver: makeSeededResolver())

        guard case .success(let resolved) = await resolver.resolve(.recipient("+15550000001")) else {
            return XCTFail("should resolve")
        }
        XCTAssertEqual(resolved.target, .participant(handle: "+15550000001", chatId: nil))
        XCTAssertNil(resolved.chat)
        XCTAssertEqual(resolved.recipientHandle, "+15550000001")
    }
}

private func makeResolverFixture() throws -> ToolTestDatabase {
    let fixture = try ToolTestDatabase(name: "send-resolver")
    try fixture.insertHandle(rowId: 1, handle: "+15555550123")
    try fixture.insertHandle(rowId: 2, handle: "+15555550124")
    try fixture.insertChat(rowId: 10, guid: "any;+;chat-test-guid")
    try fixture.joinChatHandle(chatId: 10, handleId: 1)
    try fixture.joinChatHandle(chatId: 10, handleId: 2)
    try fixture.insertChat(rowId: 11, guid: "any;-;+15555550123")
    try fixture.joinChatHandle(chatId: 11, handleId: 1)
    try fixture.insertMessage(rowId: 1, guid: "resolver-msg-1", date: 1000, isFromMe: false, handleId: 1)
    return fixture
}
