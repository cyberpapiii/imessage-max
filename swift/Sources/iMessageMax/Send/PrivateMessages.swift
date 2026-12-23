import AppKit
import Darwin
import Synchronization

/// A second copy of Messages, so that the user's own never changes. It starts
/// hidden, sends one new group and quits.
/// Its icon is in the Dock meanwhile: Messages puts it there when the link
/// arrives, even when it was launched without one.
struct PrivateMessages {
    /// Marks the copy. The value is the pid of the server that started it, so
    /// one left behind by a crash can be told from one in use.
    private static let marker = "-iMessageMaxPrivateCopy"
    private static let quitTimeout = 3.0

    /// Read once: `NSRunningApplication` can answer -1 later, and a signal to
    /// -1 goes to every process the user has.
    let pid: pid_t

    // MARK: - Telling copies apart

    /// The user's own Messages. A copy whose arguments cannot be read is not
    /// taken for it, because a process that is just gone reads that way.
    static func usersCopy() -> pid_t? {
        let copies = running()
        return copies.first { arguments(of: $0).map { !$0.contains(marker) } ?? false }
            // Left behind, then taken over by the user.
            ?? copies.first { owner(of: $0) != nil }
    }

    private static func running() -> [pid_t] {
        NSRunningApplication.runningApplications(withBundleIdentifier: MessagesLauncher.bundleID)
            .map(\.processIdentifier).filter { $0 > 0 }
    }

    /// The server that started this copy, or nil for the user's own.
    private static func owner(of pid: pid_t) -> pid_t? {
        guard let arguments = arguments(of: pid), let index = arguments.firstIndex(of: marker),
              arguments.indices.contains(index + 1), let owner = pid_t(arguments[index + 1]), owner > 0
        else { return nil }
        return owner
    }

    /// nil when the process is gone or not ours to read.
    static func arguments(of pid: pid_t) -> [String]? {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return nil }
        // A count, the executable's path, padding, then the arguments.
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        let strings = bytes[4..<size].split(separator: 0).dropFirst()
        return strings.prefix(Int(max(count, 0))).map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: - Starting and quitting. These block their thread.

    /// Closes copies whose server is gone, and any this server still has. It
    /// leaves one the user has taken over.
    static func quitLeftovers() {
        for pid in running() {
            guard let owner = owner(of: pid), owner == getpid() || kill(owner, 0) != 0 else { continue }
            if let server = WindowServer.shared, server.isFrontmost(pid) || server.hasWindowOnScreen(pid) { continue }
            Log.warning("Closing a private copy of Messages left by an earlier run")
            PrivateMessages(pid: pid).quit(force: true)
        }
    }

    /// nil when no copy started in time.
    static func launch() -> PrivateMessages? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: MessagesLauncher.bundleID)
        else { return nil }
        let configuration = MessagesLauncher.hiddenConfiguration()
        configuration.createsNewApplicationInstance = true
        // Arguments count as settings for this process alone. The second pair
        // leaves the user's saved windows out of it.
        configuration.arguments = [marker, "\(getpid())", "-ApplePersistenceIgnoreState", "YES"]
        let isLate = OneWaySwitch()
        let earlier = Set(running())
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { copy, error in
            if let error { Log.warning("A private copy of Messages did not start: \(error.localizedDescription)") }
            if let pid = copy?.processIdentifier, pid > 0, isLate.isSet {
                DispatchQueue.global().async { PrivateMessages(pid: pid).quit(force: true) }
            }
        }
        let deadline = ContinuousClock.now + .seconds(MessagesLauncher.readyTimeout)
        while ContinuousClock.now < deadline {
            if let pid = running().first(where: { !earlier.contains($0) && owner(of: $0) == getpid() }),
               NSRunningApplication(processIdentifier: pid)?.isFinishedLaunching == true {
                return PrivateMessages(pid: pid)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        isLate.set()
        for pid in running() where !earlier.contains(pid) { PrivateMessages(pid: pid).quit(force: true) }
        return nil
    }

    /// Returns once the copy is gone and macOS no longer lists it, or after
    /// 3 s. Without `force` a copy that will not quit is left running, for a
    /// later `quitLeftovers`.
    func quit(force: Bool) {
        // Never the user's, whatever the pid stands for by now.
        guard pid > 0, Self.owner(of: pid) != nil else { return }
        NSRunningApplication(processIdentifier: pid)?.terminate()
        if waitUntilGone() { return }
        guard force, Self.owner(of: pid) != nil else { return }
        kill(pid, SIGKILL)
        _ = waitUntilGone()
    }

    private func waitUntilGone() -> Bool {
        let deadline = ContinuousClock.now + .seconds(Self.quitTimeout)
        // For some milliseconds macOS lists an app that is already gone, and a
        // script would then go to it.
        while kill(pid, 0) == 0 || Self.running().contains(pid) {
            if ContinuousClock.now >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }
}

/// Set once, read from another thread.
final class OneWaySwitch: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
