import AppKit
import Darwin

/// A second copy of Messages, for when the user is in theirs. It starts
/// hidden, sends one new group and quits, and the user's copy never changes.
/// Its icon is in the Dock meanwhile: Messages puts it there when the link
/// arrives, even when it was launched without one.
enum PrivateMessages {
    /// Marks the copy, so one left behind by a crash can be told from the
    /// user's own.
    private static let marker = "-iMessageMaxPrivateCopy"
    /// Messages hands the text on after it empties the box.
    private static let handOver: TimeInterval = 2
    private static let quitTimeout: TimeInterval = 3

    /// The user's own Messages.
    static var usersCopy: NSRunningApplication? { copies.first { !isPrivate($0) } }

    static func quitLeftovers() {
        for copy in copies where isPrivate(copy) {
            Log.warning("Closing a private copy of Messages left by an earlier run")
            quit(copy, sent: false)
        }
    }

    /// Blocks its thread. nil when no copy started in time.
    static func launch() -> NSRunningApplication? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: MessagesLauncher.bundleID)
        else { return nil }
        let configuration = MessagesLauncher.hiddenConfiguration()
        configuration.createsNewApplicationInstance = true
        // Arguments count as settings for this process alone. The second one
        // leaves the user's saved windows out of it.
        configuration.arguments = [marker, "YES", "-ApplePersistenceIgnoreState", "YES"]
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            if let error { Log.warning("A private copy of Messages did not start: \(error.localizedDescription)") }
        }
        let deadline = ContinuousClock.now + .seconds(MessagesLauncher.readyTimeout)
        while ContinuousClock.now < deadline {
            if let copy = copies.first(where: isPrivate), copy.isFinishedLaunching { return copy }
            Thread.sleep(forTimeInterval: 0.05)
        }
        quitLeftovers()
        return nil
    }

    /// Blocks its thread until the copy is gone.
    static func quit(_ copy: NSRunningApplication, sent: Bool) {
        if sent { Thread.sleep(forTimeInterval: handOver) }
        copy.terminate()
        let deadline = ContinuousClock.now + .seconds(quitTimeout)
        // `isTerminated` needs a run loop, which this thread has not.
        while kill(copy.processIdentifier, 0) == 0 {
            if ContinuousClock.now >= deadline {
                kill(copy.processIdentifier, SIGKILL)
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    private static var copies: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: MessagesLauncher.bundleID)
    }

    private static func isPrivate(_ copy: NSRunningApplication) -> Bool {
        arguments(of: copy.processIdentifier).contains(marker)
    }

    static func arguments(of pid: pid_t) -> [String] {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return [] }
        // A count, the executable's path, padding, then the arguments.
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        let strings = bytes[4..<size].split(separator: 0).dropFirst()
        return strings.prefix(Int(max(count, 0))).map { String(decoding: $0, as: UTF8.self) }
    }
}
