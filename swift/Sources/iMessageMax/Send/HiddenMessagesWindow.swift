import AppKit
import ApplicationServices

/// Messages, running on a desktop that is not showing.
///
/// Messages takes keys only while it believes it is active, and activating a
/// hidden Messages puts its window on screen. So its process is assigned to a
/// desktop nobody is looking at first. The full account is in
/// docs/solutions/architecture-patterns/starting-a-new-group-chat-in-the-background.md.
///
/// Blocks its thread. Call it through `MessagesAccess.offPool`.
final class HiddenMessagesWindow: DraftWindow {
    private static let bodyIdentifier = "messageBodyField"
    /// A hung Messages must not hold the caller for AX's default 6 s a call.
    private static let answerTimeout: Float = 2
    /// Reading the whole window takes milliseconds.
    private static let walkLimit: Duration = .seconds(3)

    private let server: WindowServer
    private let pid: pid_t
    let isPrivate: Bool
    private let app: AXUIElement
    /// `AXWindows` is empty while the window is on a desktop that is not
    /// showing, but an element taken earlier keeps working.
    private var window: AXUIElement?
    private var bodyField: AXUIElement?
    private var home: UInt64?
    private var parked: UInt64?
    private var startedHidden = true
    private var hasKeyboard = false
    /// The last walk through the window was cut short.
    private var stalled = false

    init(server: WindowServer, pid: pid_t, isPrivate: Bool = false) {
        self.server = server
        self.isPrivate = isPrivate
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        // Set on the app alone, it would not cover the windows inside it.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.answerTimeout)
    }

    /// A copy that has just started lists its window once it has one.
    func waitForWindow() { _ = waitUntil(5) { !self.windows().isEmpty } }

    // MARK: - Out of sight and back

    func open() throws(GroupStartProblem) {
        guard !server.isFrontmost(pid), !server.hasWindowOnScreen(pid) else { throw .messagesInUse }
        startedHidden = isHidden
        // `AXWindows` leaves out a window on a desktop that is not showing,
        // unless the app is hidden. That window may hold a draft.
        setHidden(true)
        let desktop: UInt64
        let desktops = server.desktops()
        do throws(GroupStartProblem) {
            guard waitUntil(2, { self.isHidden }) else { throw .notAnswering }
            try findUsableWindow()
            guard let spare = desktops.spare(near: home) else { throw .noSpareDesktop }
            desktop = spare
        } catch {
            if !startedHidden { setHidden(false) }
            throw error
        }
        server.assign(pid, to: desktop)
        parked = desktop
        // Left where it was opened, it would later pull the user to a desktop
        // they never put it on.
        if home == nil { home = desktops.ordinaryShowing }
        guard waitUntil(2, { self.isHidden && self.windowIsParked }) else {
            close()
            throw .windowNotFound
        }
        setHidden(false)
        guard waitUntil(2, { !self.isHidden }) else {
            close()
            throw .windowNotFound
        }
        guard !isDisturbed() else {
            close()
            throw .messagesInUse
        }
    }

    func close() {
        guard parked != nil else { return }
        defer { parked = nil }
        // It quits next, so there is no desktop to go back to.
        guard !isPrivate else {
            setHidden(true)
            return
        }
        // The user came to Messages meanwhile. Leave it, and the keyboard,
        // where they have it.
        guard !server.isFrontmost(pid) else {
            server.assign(pid, to: 0)
            return
        }
        if hasKeyboard, let number = window.flatMap(server.windowNumber) {
            server.setKeyWindow(number, of: pid, false)
        }
        // Moving it back before it is hidden would flash the window.
        setHidden(true)
        guard waitUntil(2, { self.isHidden && !self.server.hasWindowOnScreen(self.pid) }) else {
            server.assign(pid, to: 0)
            return
        }
        pause(0.2)
        if let home {
            server.assign(pid, to: home)
            _ = waitUntil(1) { self.window.flatMap(self.server.windowNumber).flatMap(self.server.desktop(ofWindow:)) == home }
        }
        server.assign(pid, to: 0)
        // It was open on a desktop that is not showing, so it can be again.
        if !startedHidden, let home, !server.desktops().showing.contains(home) { setHidden(false) }
    }

    func isDisturbed() -> Bool {
        if server.isFrontmost(pid) { return true }
        if let parked, server.desktops().showing.contains(parked) { return true }
        return server.hasWindowOnScreen(pid)
    }

    private var windowIsParked: Bool {
        // A window that was never on screen, as after a hidden launch, is on no
        // desktop yet. It opens on the assigned one.
        guard let number = window.flatMap(server.windowNumber), let desktop = server.desktop(ofWindow: number)
        else { return true }
        return desktop == parked
    }

    // MARK: - The draft

    /// Sent to the process itself: `NSWorkspace` would activate Messages.
    func load(_ link: String) throws(GroupStartProblem) {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: link), forKeyword: AEKeyword(keyDirectObject))
        do {
            _ = try event.sendEvent(options: [.noReply, .neverInteract], timeout: 5)
        } catch {
            Log.warning("Messages refused the new-message link: \((error as NSError).code)")
            throw .windowNotFound
        }
        guard window == nil else { return }
        // Messages had no window, and the new one is on a desktop that is not
        // showing. Hidden, the app lists its windows again.
        guard waitUntil(5, { self.hasParkedWindow }) else { throw .windowNotFound }
        setHidden(true)
        let found = waitUntil(2) {
            self.window = self.windows().first { self.messageBox(in: $0) != nil }
            return self.window != nil
        }
        setHidden(false)
        guard found, waitUntil(2, { !self.isHidden }) else { throw .windowNotFound }
    }

    func recipients() -> [String] {
        descendants { string($0, kAXRoleAttribute) == kAXPopUpButtonRole }.map { string($0, kAXDescriptionAttribute) }
    }

    func body() -> String? {
        // Found again each time: the link replaces the box, and the old one
        // goes on answering that it is empty.
        bodyField = window.flatMap(messageBox(in:))
        return bodyField.flatMap(text(in:))
    }

    /// An empty box has no value, which is not the same as no answer (nil).
    private func text(in field: AXUIElement) -> String? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &value) {
        case .success: return value as? String
        case .noValue: return ""
        default: return nil
        }
    }

    func clearBody() {
        guard body()?.isEmpty == false, let bodyField else { return }
        AXUIElementSetAttributeValue(bodyField, kAXValueAttribute as CFString, "" as CFString)
        pause(0.2)
    }

    func takeKeyboard() {
        guard let number = window.flatMap(server.windowNumber) else { return }
        server.setKeyWindow(number, of: pid, true)
        hasKeyboard = true
        pause(0.2)
        guard body() != nil, let bodyField else { return }
        AXUIElementSetAttributeValue(bodyField, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(bodyField, kAXPressAction as CFString)
        pause(0.3)
    }

    func typeLetter() { post(key: 7) }
    func deleteLetter() { post(key: 51) }
    func pressReturn() { post(key: 36) }

    /// To the process alone, so nothing reaches the app the user is in.
    private func post(key: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: isDown) else { return }
            // Without modifiers the user may be holding in another app.
            event.flags = []
            event.postToPid(pid)
            // Messages can miss the first key-up and go on repeating the key.
            if !isDown { event.postToPid(pid) }
        }
    }

    // MARK: - Accessibility

    private var isHidden: Bool { read(app, kAXHiddenAttribute) as? Bool == true }

    private func setHidden(_ hidden: Bool) {
        AXUIElementSetAttributeValue(app, kAXHiddenAttribute as CFString, hidden as CFBoolean)
    }

    private func windows() -> [AXUIElement] { read(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] }

    private func messageBox(in window: AXUIElement) -> AXUIElement? {
        descendants(of: window) { string($0, kAXIdentifierAttribute) == Self.bodyIdentifier }.first
    }

    /// Messages is hidden, so every window it has is listed. The link loads
    /// into one of them, so only one may hold a message box, an empty one.
    private func findUsableWindow() throws(GroupStartProblem) {
        let windows = windows()
        var boxes: [(window: AXUIElement, field: AXUIElement)] = []
        for window in windows {
            if let field = messageBox(in: window) { boxes.append((window, field)) }
            guard !stalled else { throw .notAnswering }
        }
        guard boxes.count <= 1 else { throw .severalWindows }
        guard let window = boxes.first?.window ?? windows.first else { return }
        if read(window, kAXMinimizedAttribute) as? Bool == true { throw .messagesMinimized }
        if let field = boxes.first?.field {
            guard let draft = text(in: field) else { throw .notAnswering }
            guard isPrivate || draft.isEmpty else { throw .draftInMessages }
        }
        self.window = window
        bodyField = boxes.first?.field
        home = server.windowNumber(window).flatMap(server.desktop(ofWindow:))
    }

    private var hasParkedWindow: Bool {
        let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  (bounds["Width"] as? NSNumber)?.doubleValue ?? 0 > 300,
                  (bounds["Height"] as? NSNumber)?.doubleValue ?? 0 > 100,
                  let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            else { return false }
            return server.desktop(ofWindow: number) == parked
        }
    }

    private func descendants(_ matches: (AXUIElement) -> Bool) -> [AXUIElement] {
        window.map { descendants(of: $0, matches) } ?? []
    }

    private func descendants(of root: AXUIElement, _ matches: (AXUIElement) -> Bool) -> [AXUIElement] {
        var found: [AXUIElement] = []
        var queue = [root]
        var next = 0
        let deadline = ContinuousClock.now + Self.walkLimit
        stalled = false
        while next < queue.count, next < 5_000 {
            let element = queue[next]
            next += 1
            if matches(element) { found.append(element) }
            var children: CFTypeRef?
            let answer = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
            // Part of the window is not enough to judge the people or a draft.
            if answer == .cannotComplete || ContinuousClock.now > deadline {
                stalled = true
                return []
            }
            queue += children as? [AXUIElement] ?? []
        }
        return found
    }

    private func read(_ element: AXUIElement, _ attribute: String) -> Any? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    private func string(_ element: AXUIElement, _ attribute: String) -> String {
        read(element, attribute) as? String ?? ""
    }

    func pause(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

    private func waitUntil(_ seconds: Double, _ done: () -> Bool) -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            if done() { return true }
            pause(0.02)
        } while ContinuousClock.now < deadline
        return done()
    }
}
