import AppKit
import Foundation

protocol GroupStarting: Sendable {
    /// Sends `text` to a new group of `handles` through the Messages app. A
    /// success means Messages took the text, not that it was delivered.
    /// `isRecorded` says whether Messages has written the text to chat.db.
    func start(
        handles: [String], text: String, isRecorded: @escaping @Sendable () -> Bool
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

    let access: MessagesAccess

    func start(
        handles: [String], text: String, isRecorded: @escaping @Sendable () -> Bool
    ) async -> Result<Void, SendFailure> {
        let cancelled = OneWaySwitch()
        return await withTaskCancellationHandler {
            await MessagesAccess.offPool { startBlocking(handles, text, isRecorded, isCancelled: { cancelled.isSet }) }
        } onCancel: {
            cancelled.set()
        }
    }

    private func startBlocking(
        _ handles: [String], _ text: String, _ isRecorded: () -> Bool, isCancelled: @escaping () -> Bool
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
        // First, or a leftover would pass for the user's Messages.
        PrivateMessages.quitLeftovers()
        if let blocked = access.prepareForSend() { return notStarted(blocked) }

        func runInPrivateCopy() throws(GroupStartProblem) {
            guard let copy = PrivateMessages.launch() else { throw .windowNotFound }
            var mayHaveSent = true
            defer {
                let userCame = server.isFrontmost(copy.pid)
                // Quitting too soon could lose the message.
                copy.quit(force: !mayHaveSent || Self.waitForRecord(isRecorded))
                // They wanted Messages and got the copy that just quit.
                if userCame, let pid = PrivateMessages.usersCopy() {
                    NSRunningApplication(processIdentifier: pid)?.activate()
                }
            }
            let start = GroupStart(window: HiddenMessagesWindow(server: server, pid: copy.pid), isCancelled: isCancelled)
            do throws(GroupStartProblem) {
                try start.runAvoidingTheUser(handles: handles, text: text)
            } catch {
                mayHaveSent = error == .notAcknowledged
                throw error
            }
        }
        do throws(GroupStartProblem) {
            let outcome = ScriptGate.shared.withoutScripts { () -> GroupStartProblem? in
                do throws(GroupStartProblem) { try runInPrivateCopy(); return nil } catch { return error }
            }
            guard let outcome else { throw .notAnswering }
            if let problem = outcome { throw problem }
            return .success(())
        } catch {
            Log.warning("New group not started: \(error)")
            return .failure(SendFailure(
                .groupNotStarted(error), disposition: error == .notAcknowledged ? .mayHaveCompleted : .notStarted))
        }
    }

    /// The daemon behind Messages does the sending, and by then it has the
    /// message.
    private static func waitForRecord(_ isRecorded: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(recordTimeout)
        while ContinuousClock.now < deadline {
            if isRecorded() { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Log.warning("The message is not in chat.db yet, so the private copy of Messages is not forced to quit")
        return false
    }
}
