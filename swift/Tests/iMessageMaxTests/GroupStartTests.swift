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

    private func start(_ window: FakeWindow, cancelled: Bool = false) -> GroupStart {
        GroupStart(window: window, isCancelled: { cancelled }, times: .init(settle: 0.02, load: 0.05, key: 0.05, send: 0.05))
    }

    private func run(_ window: FakeWindow, cancelled: Bool = false) -> GroupStartProblem? {
        do throws(GroupStartProblem) {
            try start(window, cancelled: cancelled).run(handles: Self.people, text: window.text)
            return nil
        } catch { return error }
    }

    private func assertNothingSent(
        _ problem: GroupStartProblem, _ window: FakeWindow, cancelled: Bool = false, line: UInt = #line
    ) {
        XCTAssertEqual(run(window, cancelled: cancelled), problem, line: line)
        XCTAssertFalse(window.steps.contains("return"), "\(window.steps)", line: line)
        XCTAssertEqual(window.steps.last, "close", line: line)
        XCTAssertTrue((window.draft ?? "").isEmpty, "a draft is left behind", line: line)
    }

    func testReturnIsPressedOnceAfterTheTypingCheck() {
        let window = FakeWindow()
        XCTAssertNil(run(window))
        XCTAssertEqual(window.steps, ["open", "load", "keyboard", "letter", "delete", "return", "close"])
    }

    /// The link has not arrived, so the box still shows the user's own draft.
    func testADraftThatIsNotOursIsNeverCleared() {
        let window = FakeWindow()
        window.draft = "half a thought"
        window.chips = []
        window.loadsText = { _ in "half a thought" }
        XCTAssertNotNil(run(window))
        XCTAssertEqual(window.draft, "half a thought")
        XCTAssertFalse(window.steps.contains("clear"))
    }

    func testTheUsersArrivalLeadsToAnotherTryAndOneReturn() throws {
        func attempts(_ windows: [FakeWindow]) -> GroupStartProblem? {
            var next = windows.makeIterator()
            do throws(GroupStartProblem) {
                try GroupStart.avoidingTheUser { () throws(GroupStartProblem) in
                    let window = next.next()!
                    try start(window).run(handles: Self.people, text: window.text)
                }
                return nil
            } catch { return error }
        }
        func returns(_ windows: [FakeWindow]) -> Int { windows.flatMap(\.steps).filter { $0 == "return" }.count }
        func disturbed() -> FakeWindow { let window = FakeWindow(); window.disturbedAt = "letter"; return window }

        let once = [disturbed(), FakeWindow()]
        XCTAssertNil(attempts(once))
        XCTAssertEqual(returns(once), 1)

        let always = [disturbed(), disturbed(), disturbed()]
        XCTAssertEqual(attempts(always), .messagesInUse)
        XCTAssertEqual(returns(always), 0)

        // Return may have worked, so a second try could send twice.
        let unanswered = [FakeWindow(), FakeWindow()]
        unanswered[0].takesReturn = false
        XCTAssertEqual(attempts(unanswered), .notAcknowledged)
        XCTAssertEqual(returns(unanswered), 1)
    }

    func testTheRecordIsWatchedFromReturnOnAndNotBefore() throws {
        let window = FakeWindow()
        var stepsBefore: [[String]] = []
        var group = start(window)
        group.willPressReturn = { stepsBefore.append(window.steps) }
        try group.run(handles: Self.people, text: window.text)
        XCTAssertEqual(stepsBefore, [["open", "load", "keyboard", "letter", "delete"]])

        let stopped = FakeWindow()
        stopped.takesKeys = false
        group = start(stopped)
        group.willPressReturn = { XCTFail("Return was never pressed") }
        XCTAssertThrowsError(try group.run(handles: Self.people, text: stopped.text))
    }

    func testTheWindowOpensInACornerNoOtherDisplayShows() {
        let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let right = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        func corner(_ display: CGRect, _ all: [CGRect]) -> CGRect { WindowServer.Desktops.corner(on: display, among: all) }
        XCTAssertEqual(corner(main, [main]).origin, CGPoint(x: 1727, y: 1065))
        XCTAssertEqual(corner(right, [main, right]).minX, right.maxX - 1)
        let beside = corner(main, [main, right])
        XCTAssertEqual(beside.maxX, 1, "it would show on the display to the right")
        XCTAssertTrue(beside.intersection(right).isEmpty)
    }

    func testTheWindowPositionIsWrittenTheWayAppKitReadsIt() {
        let saved = PrivateMessages.savedFrame(CGRect(x: 1727, y: 1116, width: 852, height: 1000), mainHeight: 1117)
        XCTAssertTrue(saved.hasPrefix("1727 -999 852 1000 0 0 "), saved)
        XCTAssertTrue(saved.hasSuffix(" 1117 "), saved)
    }

    /// Both copies of Messages save their window position in one setting.
    func testTheUsersWindowPositionComesBack() throws {
        final class Setting: @unchecked Sendable { var value: String?; var copyIsRunning = false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let setting = Setting()
        let file = folder.appendingPathComponent("position")
        let saved = SavedPosition(
            file: file, read: { setting.value }, write: { setting.value = $0 }, isCopyRunning: { setting.copyIsRunning })
        let users = "352 -63 852 1068 0 0 1728 1084 "
        let corner = "1727 -948 853 1000 0 0 1728 1084 "

        // Another server's copy still runs, so its corner stays until it quits.
        setting.value = users
        saved.remember()
        setting.value = corner
        setting.copyIsRunning = true
        saved.remember()
        saved.putBack()
        XCTAssertEqual(setting.value, corner)
        setting.copyIsRunning = false
        saved.putBack()
        XCTAssertEqual(setting.value, users)
        XCTAssertFalse(saved.needsPuttingBack)

        // The user moved their own window meanwhile.
        saved.remember()
        setting.value = "10 10 900 900 0 0 1728 1084 "
        saved.putBack()
        XCTAssertEqual(setting.value, "10 10 900 900 0 0 1728 1084 ")

        // There was none before, and macOS moved the copy out of the corner.
        setting.value = nil
        saved.remember()
        setting.value = "875 0 853 1000 0 0 1728 1084 "
        XCTAssertTrue(saved.needsPuttingBack)
        saved.putBack()
        XCTAssertNil(setting.value)

        // A copy that started late saves its position after the others quit.
        setting.value = users
        saved.remember()
        saved.putBack()
        setting.value = corner
        saved.putBack()
        XCTAssertEqual(setting.value, users)
    }

    func testAProcessIsKnownByItsArguments() {
        XCTAssertEqual(PrivateMessages.arguments(of: getpid()), CommandLine.arguments)
        XCTAssertNil(PrivateMessages.arguments(of: -1))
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
        XCTAssertEqual(two.spare, 3)
        let one = WindowServer.Desktops(displays: [["Current Space": space(1), "Spaces": [space(1)]]])
        XCTAssertNil(one.spare)
        let fullScreen = WindowServer.Desktops(displays: [["Current Space": space(9, 4), "Spaces": [space(1), space(9, 4)]]])
        XCTAssertEqual(fullScreen.spare, 1)
        XCTAssertNil(WindowServer.Desktops(displays: []).spare)
    }
}
