import XCTest
@testable import iMessageMax

/// Return sends to real people and cannot be taken back, so these pin what
/// must be true before it is pressed.
final class GroupStartTests: XCTestCase {
    private static let people = ["+15550000001", "kim@example.com"]
    private static let chips = ["+1 (555) 000-0001, +15550000001", "Kim Poe, kim@example.com"]

    private final class FakeWindow: DraftWindow {
        var draft: String? = ""
        var chips = GroupStartTests.chips
        var loadsText: (String) -> String? = { $0 }
        var takesKeys = true
        var takesReturn = true
        var openProblem: GroupStartProblem?
        var isPrivate = false
        /// The user arrives when this step runs.
        var disturbedAt: String?
        /// Runs before each step, to change what Messages shows.
        var before: (String) -> Void = { _ in }
        private(set) var steps: [String] = []
        private var disturbed = false
        let text: String

        init(text: String = "hi") { self.text = text }

        private func step(_ name: String) {
            before(name)
            steps.append(name)
            if name == disturbedAt { disturbed = true }
        }

        func open() throws(GroupStartProblem) {
            if let openProblem { throw openProblem }
            step("open")
        }
        func load(_ link: String) throws(GroupStartProblem) {
            step("load")
            draft = loadsText(text)
        }
        func recipients() -> [String] { chips }
        func body() -> String? { draft }
        func isDisturbed() -> Bool { disturbed }
        func takeKeyboard() { step("keyboard") }
        func typeLetter() { step("letter"); if takesKeys { draft? += "x" } }
        func deleteLetter() { step("delete"); if takesKeys { draft?.removeLast() } }
        func pressReturn() { step("return"); if takesReturn { draft = "" } }
        func clearBody() { step("clear"); draft = "" }
        func close() { step("close") }
        func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: 0.002) }
    }

    private func run(_ window: FakeWindow, cancelled: Bool = false) -> GroupStartProblem? {
        do throws(GroupStartProblem) {
            let start = GroupStart(window: window, isCancelled: { cancelled }, times: .init(settle: 0.02, load: 0.05, key: 0.05, send: 0.05))
            try start.run(handles: Self.people, text: window.text)
            return nil
        } catch { return error }
    }

    private func assertNothingSent(
        _ problem: GroupStartProblem, _ window: FakeWindow, cancelled: Bool = false, line: UInt = #line
    ) {
        XCTAssertEqual(run(window, cancelled: cancelled), problem, line: line)
        XCTAssertFalse(window.steps.contains("return"), "\(window.steps)", line: line)
        XCTAssertEqual(window.steps.last, "close", line: line)
        XCTAssertEqual(window.steps.contains("clear"), window.steps.contains("load"), "a draft is left behind", line: line)
    }

    func testReturnIsPressedOnceAfterTheTypingCheck() {
        let window = FakeWindow()
        XCTAssertNil(run(window))
        XCTAssertEqual(window.steps, ["open", "load", "keyboard", "letter", "delete", "return", "close"])
    }

    func testAnUnsentDraftOfTheUsersIsLeftAlone() {
        let window = FakeWindow()
        window.draft = "half a thought"
        XCTAssertEqual(run(window), .draftInMessages)
        XCTAssertEqual(window.steps, ["open", "close"])
        XCTAssertEqual(window.draft, "half a thought")
    }

    /// The user's copy keeps showing that conversation, and Messages keeps the
    /// draft with it.
    func testAPrivateCopyMayLeaveAConversationThatHasADraft() {
        let window = FakeWindow()
        window.isPrivate = true
        window.draft = "half a thought"
        XCTAssertNil(run(window))
    }

    func testOnlyTheUsersOwnWindowLeadsToAPrivateCopy() {
        for problem in [GroupStartProblem.messagesInUse, .messagesMinimized, .draftInMessages, .severalWindows] {
            XCTAssertTrue(problem.isAboutTheUsersWindow, "\(problem)")
        }
        // A second try after Return could send twice.
        for problem in [GroupStartProblem.notAcknowledged, .cancelled, .notReachable([]), .textDiffers, .recipientsDiffer] {
            XCTAssertFalse(problem.isAboutTheUsersWindow, "\(problem)")
        }
    }

    func testAProcessIsKnownByItsArguments() {
        XCTAssertEqual(PrivateMessages.arguments(of: getpid()), CommandLine.arguments)
        XCTAssertEqual(PrivateMessages.arguments(of: -1), [])
    }

    func testAWindowThatCannotOpenIsNotTouched() {
        let window = FakeWindow()
        window.openProblem = .messagesInUse
        XCTAssertEqual(run(window), .messagesInUse)
        XCTAssertEqual(window.steps, [])
    }

    func testWrongPeopleSendNothing() {
        let wrong = [
            [], [Self.chips[0]], Self.chips + ["+1 (555) 000-0009, +15550000009"],
            [Self.chips[0], Self.chips[0]], [Self.chips[0], "Kim Poe, kim@example.org"],
        ]
        for chips in wrong {
            let window = FakeWindow()
            window.chips = chips
            assertNothingSent(.recipientsDiffer, window)
        }
    }

    func testPeopleWhoChangeAfterTheFirstLookSendNothing() {
        let window = FakeWindow()
        window.before = { if $0 == "delete" { window.chips.removeLast() } }
        assertNothingSent(.recipientsDiffer, window)
    }

    func testSomeoneMessagesCannotReachSendsNothing() {
        let window = FakeWindow()
        window.chips[1] += ", Not registered"
        assertNothingSent(.notReachable(["kim@example.com"]), window)
    }

    func testAlteredTextSendsNothing() {
        let window = FakeWindow(text: "a & b")
        window.loadsText = { _ in "a " }
        assertNothingSent(.textDiffers, window)
        let gone = FakeWindow()
        gone.loadsText = { _ in nil }
        assertNothingSent(.windowNotFound, gone)
    }

    func testMessagesThatIgnoresKeysSendsNothing() {
        let window = FakeWindow()
        window.takesKeys = false
        assertNothingSent(.keysNotReceived, window)
    }

    func testTheUserArrivingAtAnyStepSendsNothing() {
        for step in ["load", "keyboard", "letter", "delete"] {
            let window = FakeWindow()
            window.disturbedAt = step
            assertNothingSent(.messagesInUse, window)
        }
    }

    func testACancelledCallSendsNothing() {
        assertNothingSent(.cancelled, FakeWindow(), cancelled: true)
    }

    func testTextStillInTheBoxAfterReturnIsNotASuccess() {
        let window = FakeWindow()
        window.takesReturn = false
        XCTAssertEqual(run(window), .notAcknowledged)
        XCTAssertEqual(window.steps.filter { $0 == "return" }.count, 1)
        XCTAssertEqual(window.steps.suffix(2), ["clear", "close"])
    }

    func testABoxThatCannotBeReadAfterReturnIsNotASuccess() {
        let window = FakeWindow()
        window.takesReturn = false
        window.before = { if $0 == "return" { window.draft = nil } }
        XCTAssertEqual(run(window), .notAcknowledged)
    }

    func testARecipientIsReadFromItsAddressAndNotItsName() {
        func read(_ description: String) -> DraftRecipient? { DraftRecipient(description: description, among: Self.people) }
        XCTAssertEqual(read("Lee, Sam, Jr., +15550000001")?.handle, Self.people[0])
        XCTAssertEqual(read("Kim Poe, Kim@Example.com")?.handle, Self.people[1])
        XCTAssertEqual(read("kim@example.com")?.unreachable, false)
        XCTAssertNil(read("+155500000011"))
        XCTAssertNil(read("not kim@example.com"))
    }

    func testTheLinkCarriesAnyTextUnharmed() throws {
        let text = "50% off & \"more\" + café 👩🏽‍🚀\n?body=#x"
        let link = GroupDraft.link(handles: Self.people, text: text)
        XCTAssertTrue(link.hasPrefix("imessage:open?addresses=%2B15550000001,kim%40example%2Ecom&body="), link)
        let body = try XCTUnwrap(link.components(separatedBy: "&body=").last)
        XCTAssertEqual(body.removingPercentEncoding, text)
        XCTAssertEqual(link.filter { "&?#+ ".contains($0) }.count, 2)
    }

    func testTheSpareDesktopIsNeverOneOnScreen() {
        func space(_ id: Int, _ type: Int = 0) -> [String: Any] { ["id64": id, "type": type] }
        let two = WindowServer.Desktops(displays: [
            ["Current Space": space(1), "Spaces": [space(1), space(2), space(3)]],
            ["Current Space": space(9, 4), "Spaces": [space(8), space(9, 4)]],
        ])
        XCTAssertEqual(two.spare(near: 2), 3)
        XCTAssertEqual(two.spare(near: 8), 8)
        XCTAssertEqual(two.spare(near: nil), 3)
        XCTAssertEqual(two.ordinaryShowing, 1)
        let one = WindowServer.Desktops(displays: [["Current Space": space(1), "Spaces": [space(1)]]])
        XCTAssertNil(one.spare(near: 1))
        let fullScreen = WindowServer.Desktops(displays: [["Current Space": space(9, 4), "Spaces": [space(1), space(9, 4)]]])
        XCTAssertEqual(fullScreen.spare(near: 1), 1)
        XCTAssertNil(WindowServer.Desktops(displays: []).spare(near: nil))
    }
}
