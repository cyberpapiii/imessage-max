import AppKit
import Darwin
import IMessageMaxContract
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

    static var isAnyRunning: Bool { running().contains { owner(of: $0) != nil } }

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

    /// Copies whose server is gone, and any this server still has, except one
    /// the user has taken over.
    static func leftovers() -> [PrivateMessages] {
        running().filter { pid in
            guard let owner = owner(of: pid), owner == getpid() || kill(owner, 0) != 0 else { return false }
            guard let server = WindowServer.shared else { return true }
            return !server.isFrontmost(pid) && !server.showsMoreThanSliver(pid)
        }.map { PrivateMessages(pid: $0) }
    }

    static func quitLeftovers() {
        for copy in leftovers() {
            Log.warning("Closing a private copy of Messages left by an earlier run")
            copy.quit()
        }
        // That copy may be gone already.
        SavedPosition.shared.putBack()
    }

    /// nil when no copy started in time. Its window opens at `frame`, which
    /// is in the window server's coordinates.
    static func launch(windowAt frame: CGRect) -> PrivateMessages? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: MessagesLauncher.bundleID)
        else { return nil }
        let configuration = MessagesLauncher.hiddenConfiguration()
        configuration.createsNewApplicationInstance = true
        // Arguments count as settings for this process alone. The others leave
        // the user's saved windows out of it, and give it a window position of
        // its own.
        configuration.arguments = [
            marker, "\(getpid())", "-ApplePersistenceIgnoreState", "YES",
            "-\(SavedPosition.key)", "\"\(savedFrame(frame))\"",
        ]
        SavedPosition.shared.remember()
        defer { SavedPosition.shared.putBack() }
        let isLate = OneWaySwitch()
        let earlier = Set(running())
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { copy, error in
            if let error { Log.warning("A private copy of Messages did not start: \(error.localizedDescription)") }
            if let pid = copy?.processIdentifier, pid > 0, isLate.isSet {
                DispatchQueue.global().async { PrivateMessages(pid: pid).quit() }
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
        for pid in running() where !earlier.contains(pid) && owner(of: pid) == getpid() {
            PrivateMessages(pid: pid).quit()
        }
        return nil
    }

    /// AppKit's form for a saved window position: the window, then its screen,
    /// both measured up from the bottom of the main display.
    static func savedFrame(_ frame: CGRect, mainHeight: CGFloat = CGDisplayBounds(CGMainDisplayID()).height) -> String {
        let y = mainHeight - frame.maxY
        return [frame.minX, y, frame.width, frame.height].map { "\(Int($0))" }.joined(separator: " ")
            + " 0 0 \(Int(CGDisplayBounds(CGMainDisplayID()).width)) \(Int(mainHeight)) "
    }

    /// Asks the copy to quit, and after `patience` seconds makes it. Returns
    /// once it is gone and macOS no longer lists it.
    func quit(patience: Double = quitTimeout) {
        defer { SavedPosition.shared.putBack() }
        // Never the user's, whatever the pid stands for by now.
        guard pid > 0, Self.owner(of: pid) != nil else { return }
        NSRunningApplication(processIdentifier: pid)?.terminate()
        if waitUntilGone(patience) { return }
        guard Self.owner(of: pid) != nil else { return }
        kill(pid, SIGKILL)
        _ = waitUntilGone(Self.quitTimeout)
    }

    private func waitUntilGone(_ seconds: Double) -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        // For some milliseconds macOS lists an app that is already gone, and a
        // script would then go to it.
        while kill(pid, 0) == 0 || Self.running().contains(pid) {
            if ContinuousClock.now >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }
}

/// The window position both copies of Messages keep in one setting. The private
/// copy saves its corner there while it runs, so the user's waits in a file,
/// which also outlasts a crash.
struct SavedPosition: Sendable {
    static let key = "NSWindow Frame CKMessagesSceneDelegate"
    /// Tells the copy's window from the user's, wherever macOS moves it.
    static let copyWidth: CGFloat = 853

    static let shared = SavedPosition(
        file: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(ServiceDefaults.tokenPath)
            .deletingLastPathComponent().appendingPathComponent(ServiceDefaults.windowPositionFileName),
        read: {
            let app = MessagesLauncher.bundleID as CFString
            CFPreferencesAppSynchronize(app)
            return CFPreferencesCopyAppValue(key as CFString, app) as? String
        },
        write: {
            let app = MessagesLauncher.bundleID as CFString
            CFPreferencesSetAppValue(key as CFString, $0 as CFString?, app)
            CFPreferencesAppSynchronize(app)
        },
        isCopyRunning: { PrivateMessages.isAnyRunning })

    let file: URL
    let read: @Sendable () -> String?
    /// With nil, Messages picks a position itself.
    let write: @Sendable (String?) -> Void
    let isCopyRunning: @Sendable () -> Bool

    /// Call before a copy starts.
    func remember() {
        let current = read()
        // Then the file has the user's, from a copy that crashed or belongs to
        // another server.
        if let current, Self.isTheCopys(current) { return }
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try Data((current ?? "").utf8).write(to: file, options: .atomic)
        } catch {
            Log.warning("Cannot keep the position of the Messages window: \(error.localizedDescription)")
        }
    }

    /// Does nothing while any copy runs: the last one to quit does it. A
    /// position that the user's Messages saved last stays.
    func putBack() {
        guard needsPuttingBack, !isCopyRunning() else { return }
        if let current = read(), Self.isTheCopys(current) {
            let kept = (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            write(kept.isEmpty ? nil : kept)
        }
        try? FileManager.default.removeItem(at: file)
    }

    var needsPuttingBack: Bool {
        FileManager.default.fileExists(atPath: file.path) || read().map(Self.isTheCopys) ?? false
    }

    static func isTheCopys(_ position: String) -> Bool {
        let numbers = position.split(separator: " ").compactMap { Double($0) }
        return numbers.count >= 4 && numbers[2] == Double(copyWidth)
    }
}

/// Set once, read from another thread.
final class OneWaySwitch: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
