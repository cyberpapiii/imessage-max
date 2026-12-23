import Foundation

typealias ScriptExecutor = @Sendable (_ script: String, _ arguments: [String]) -> Result<Osascript.Output, SendError>

/// Bounds how many osascript processes run at once. Messages handles Apple
/// events one at a time anyway, so more scripts in parallel only add
/// processes, pipe readers and threads. Unbounded, a burst of sends exhausted
/// GCD's threads and scripts that had finished were reported as timeouts.
///
/// A script's own 30 s timeout starts when it gets a slot, never while it
/// waits for one, so a queue of quick scripts does not turn into false
/// timeouts. A script that waits longer than `waitLimit` for a slot never
/// runs and fails as `messagesAppUnavailable`, which the send reports as not
/// started.
final class ScriptGate: Sendable {
    static let shared = ScriptGate(slots: 4, waitLimit: .seconds(60)) { script, arguments in
        // Messages may have quit while the script waited for its slot, and the
        // script would start it with its window.
        guard MessagesLauncher.isRunning || MessagesLauncher.ensureRunningHidden(reason: "a script")
        else { return .failure(.messagesAppUnavailable) }
        return Osascript.run(script, arguments: arguments)
    }

    private let slots: DispatchSemaphore
    private let count: Int
    private let waitLimit: DispatchTimeInterval
    private let execute: ScriptExecutor

    init(
        slots: Int,
        waitLimit: DispatchTimeInterval,
        execute: @escaping ScriptExecutor = { Osascript.run($0, arguments: $1) }
    ) {
        self.slots = DispatchSemaphore(value: slots)
        count = slots
        self.waitLimit = waitLimit
        self.execute = execute
    }

    func run(_ script: String, arguments: [String]) -> Result<Osascript.Output, SendError> {
        guard slots.wait(timeout: .now() + waitLimit) == .success else {
            Log.warning("AppleScript not run: no free slot within the wait limit, earlier scripts are still running")
            return .failure(.messagesAppUnavailable)
        }
        defer { slots.signal() }
        return execute(script, arguments)
    }

    /// Runs `body` while no script runs. A script names Messages by its
    /// bundle id, so with two copies running it could reach the one that is
    /// about to quit. One caller at a time. nil when scripts kept running.
    func withoutScripts<T>(_ body: () -> T) -> T? {
        var held = 0
        defer { for _ in 0..<held { slots.signal() } }
        let deadline = DispatchTime.now() + waitLimit
        while held < count {
            guard slots.wait(timeout: deadline) == .success else { return nil }
            held += 1
        }
        return body()
    }
}
