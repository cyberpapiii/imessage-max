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
    /// Where the user's Messages opens its window next. Unknown for a copy
    /// left behind.
    private var usersPosition: String?

    init(pid: pid_t) { self.pid = pid }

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

    /// Copies whose server is gone, and any this server still has, except one
    /// the user has taken over.
    static func leftovers() -> [PrivateMessages] {
        running().filter { pid in
            guard let owner = owner(of: pid), owner == getpid() || kill(owner, 0) != 0 else { return false }
            guard let server = WindowServer.shared else { return true }
            return !server.isFrontmost(pid) && !server.hasWindowOnScreen(pid)
        }.map { PrivateMessages(pid: $0) }
    }

    static func quitLeftovers() {
        for copy in leftovers() {
            Log.warning("Closing a private copy of Messages left by an earlier run")
            copy.quit()
        }
        // The Mac may have stopped before a copy could put it back.
        SavedPosition.putBack(nil)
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
        let usersPosition = SavedPosition.current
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
                var copy = PrivateMessages(pid: pid)
                copy.usersPosition = usersPosition.flatMap { SavedPosition.isCorner($0) ? nil : $0 }
                return copy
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
        // Never the user's, whatever the pid stands for by now.
        guard pid > 0, Self.owner(of: pid) != nil else { return }
        defer { SavedPosition.putBack(usersPosition) }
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

/// The window position both copies of Messages keep in one place. The private
/// copy saves its corner there while it runs.
enum SavedPosition {
    static let key = "NSWindow Frame CKMessagesSceneDelegate"
    private static var app: CFString { MessagesLauncher.bundleID as CFString }

    static var current: String? {
        CFPreferencesAppSynchronize(app)
        return CFPreferencesCopyAppValue(key as CFString, app) as? String
    }

    /// Leaves a position alone that the user's Messages has saved meanwhile.
    /// With nil, Messages picks a position itself.
    static func putBack(_ position: String?) {
        guard isInCorner else { return }
        CFPreferencesSetAppValue(key as CFString, position as CFString?, app)
        CFPreferencesAppSynchronize(app)
    }

    static var isInCorner: Bool { current.map(isCorner) ?? false }

    /// Only a sliver of the window is on its screen.
    static func isCorner(_ position: String) -> Bool {
        let numbers = position.split(separator: " ").prefix(8).compactMap { Double($0) }
        guard numbers.count == 8 else { return false }
        let (x, width, screenX, screenWidth) = (numbers[0], numbers[2], numbers[4], numbers[6])
        return x >= screenX + screenWidth - 2 || x + width <= screenX + 2
    }
}

/// Set once, read from another thread.
final class OneWaySwitch: Sendable {
    private let value = Mutex(false)
    var isSet: Bool { value.withLock { $0 } }
    func set() { value.withLock { $0 = true } }
}
