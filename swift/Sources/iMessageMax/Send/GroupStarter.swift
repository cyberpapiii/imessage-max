import AppKit
import Foundation

typealias RecordWatch = @Sendable () -> @Sendable () -> Bool

protocol GroupStarting: Sendable {
    /// Sends `text` to a new group of `handles` through the Messages app. A
    /// success means Messages took the text, not that it was delivered.
    /// `watchForRecord` runs right before Return. What it returns says whether
    /// Messages has written the text to chat.db since.
    func start(
        handles: [String], text: String, watchForRecord: @escaping RecordWatch
    ) async -> Result<Void, SendFailure>
}

/// What stands in the way of starting a group on this Mac, for diagnose.
struct GroupStartReadiness: Equatable {
    var accessibility = false
    var macOSSupported = true
    var spareDesktop = true

    static func current() -> GroupStartReadiness {
        GroupStartReadiness(
            accessibility: AccessibilityPermission.status().ok,
            macOSSupported: WindowServer.shared != nil,
            spareDesktop: WindowServer.shared?.desktops().spare != nil)
    }
}

/// AppleScript cannot make a group, so this fills in a new message in
/// Messages itself, on a desktop nobody is looking at. It does that in a
/// private copy, so the user's own Messages never changes.
struct LiveGroupStarter: GroupStarting {
    /// One private copy at a time.
    private static let turn = DispatchSemaphore(value: 1)
    private static let turnLimit: DispatchTimeInterval = .seconds(30)
    private static let recordTimeout = 10.0
    /// How long a copy whose message is not in chat.db yet may take to quit.
    private static let unrecordedPatience = 30.0

    let access: MessagesAccess

    func start(
        handles: [String], text: String, watchForRecord: @escaping RecordWatch
    ) async -> Result<Void, SendFailure> {
        let cancelled = OneWaySwitch()
        return await withTaskCancellationHandler {
            await MessagesAccess.offPool { startBlocking(handles, text, watchForRecord, isCancelled: { cancelled.isSet }) }
        } onCancel: {
            cancelled.set()
        }
    }

    private func startBlocking(
        _ handles: [String], _ text: String, _ watchForRecord: @escaping RecordWatch, isCancelled: @escaping () -> Bool
    ) -> Result<Void, SendFailure> {
        func notStarted(_ error: SendError) -> Result<Void, SendFailure> {
            .failure(SendFailure(error, disposition: .notStarted))
        }
        guard let server = WindowServer.shared else { return notStarted(.groupNotStarted(.macOSUnsupported)) }
        guard AccessibilityPermission.status().ok else { return notStarted(.accessibilityPermissionRequired) }
        guard Self.turn.wait(timeout: .now() + Self.turnLimit) == .success else {
            return notStarted(.messagesAppUnavailable)
        }
        defer { Self.turn.signal() }
        func runInPrivateCopy() throws(GroupStartProblem) {
            let desktops = server.desktops()
            guard let desktop = desktops.spare else { throw .noSpareDesktop }
            guard let corner = desktops.corner(onDisplayWith: desktop),
                  let copy = PrivateMessages.launch(windowAt: corner)
            else { throw .windowNotFound }
            var isRecorded: (() -> Bool)?
            var userCame = false
            let window = HiddenMessagesWindow(server: server, pid: copy.pid, userCame: { userCame = true })
            let start = GroupStart(
                window: window, isCancelled: isCancelled, willPressReturn: { isRecorded = watchForRecord() })
            defer {
                // Quitting too soon could lose the message.
                let isSafe = isRecorded.map(Self.waitForRecord) ?? true
                userCame = userCame || server.isFrontmost(copy.pid)
                if isSafe { copy.quit() } else { copy.quit(patience: Self.unrecordedPatience) }
                // Only now: before, their window would open in the copy's corner.
                if userCame { Self.showUsersMessages() }
            }
            try start.run(handles: handles, text: text)
        }
        // A script could reach the copy, or one left behind.
        let outcome = ScriptGate.shared.withoutScripts { () -> Result<Void, SendFailure> in
            // First, or a leftover would pass for the user's Messages.
            PrivateMessages.quitLeftovers()
            if let blocked = access.prepareForSend() { return notStarted(blocked) }
            do throws(GroupStartProblem) {
                try GroupStart.avoidingTheUser(runInPrivateCopy)
                return .success(())
            } catch {
                Log.warning("New group not started: \(error)")
                return .failure(SendFailure(
                    .groupNotStarted(error), disposition: error == .notAcknowledged ? .mayHaveCompleted : .notStarted))
            }
        }
        return outcome ?? notStarted(.groupNotStarted(.notAnswering))
    }

    /// For the start of the helper. Blocks its thread.
    static func quitLeftovers() {
        guard !PrivateMessages.leftovers().isEmpty || SavedPosition.shared.needsPuttingBack else { return }
        turn.wait()
        defer { turn.signal() }
        _ = ScriptGate.shared.withoutScripts { PrivateMessages.quitLeftovers() }
    }

    /// The user wanted Messages and clicked the copy.
    private static func showUsersMessages() {
        guard let pid = PrivateMessages.usersCopy() else { return }
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    /// The daemon behind Messages does the sending, and by then it has the
    /// message.
    private static func waitForRecord(_ isRecorded: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(recordTimeout)
        while ContinuousClock.now < deadline {
            if isRecorded() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Log.warning("The message is not in chat.db yet, so the private copy of Messages gets longer to quit")
        return false
    }
}
