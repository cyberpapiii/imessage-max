import AppKit
import Foundation
import Synchronization

protocol GroupStarting: Sendable {
    /// Sends `text` to a new group of `handles` through the Messages app. A
    /// success means Messages took the text, not that it was delivered.
    func start(handles: [String], text: String) async -> Result<Void, SendFailure>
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
            spareDesktop: WindowServer.shared?.desktops().spare(near: nil) != nil)
    }
}

/// AppleScript cannot make a group, so this fills in a new message in
/// Messages itself, on a desktop nobody is looking at. It uses the user's own
/// Messages when that is free, and a private copy when it is not.
struct LiveGroupStarter: GroupStarting {
    /// Messages has one window to compose in.
    private static let turn = DispatchSemaphore(value: 1)
    private static let turnLimit: DispatchTimeInterval = .seconds(30)

    let access: MessagesAccess

    func start(handles: [String], text: String) async -> Result<Void, SendFailure> {
        let cancelled = Flag()
        return await withTaskCancellationHandler {
            await MessagesAccess.offPool { startBlocking(handles, text, isCancelled: { cancelled.isSet }) }
        } onCancel: {
            cancelled.set()
        }
    }

    private func startBlocking(
        _ handles: [String], _ text: String, isCancelled: @escaping () -> Bool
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

        func run(in copy: NSRunningApplication, isPrivate: Bool) throws(GroupStartProblem) {
            let window = HiddenMessagesWindow(server: server, pid: copy.processIdentifier, isPrivate: isPrivate)
            if isPrivate { window.waitForWindow() }
            try GroupStart(window: window, isCancelled: isCancelled).run(handles: handles, text: text)
        }
        func runInPrivateCopy() throws(GroupStartProblem) {
            guard let copy = PrivateMessages.launch() else { throw .windowNotFound }
            var sent = true
            defer {
                let userCame = server.isFrontmost(copy.processIdentifier)
                PrivateMessages.quit(copy, sent: sent)
                // They wanted Messages and got the copy that just quit.
                if userCame { PrivateMessages.usersCopy?.activate() }
            }
            do throws(GroupStartProblem) {
                try run(in: copy, isPrivate: true)
            } catch {
                sent = error == .notAcknowledged
                throw error
            }
        }
        do throws(GroupStartProblem) {
            do throws(GroupStartProblem) {
                guard let messages = PrivateMessages.usersCopy else { throw .windowNotFound }
                try run(in: messages, isPrivate: false)
            } catch where error.isAboutTheUsersWindow {
                Log.info("The user is in Messages (\(error)); starting the group in a private copy")
                let outcome = ScriptGate.shared.withoutScripts { () -> GroupStartProblem? in
                    do throws(GroupStartProblem) { try runInPrivateCopy(); return nil } catch { return error }
                }
                guard let outcome else { throw .notAnswering }
                if let problem = outcome { throw problem }
            }
            return .success(())
        } catch {
            Log.warning("New group not started: \(error)")
            return .failure(SendFailure(
                .groupNotStarted(error), disposition: error == .notAcknowledged ? .mayHaveCompleted : .notStarted))
        }
    }

    private final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock { $0 } }
        func set() { value.withLock { $0 = true } }
    }
}
