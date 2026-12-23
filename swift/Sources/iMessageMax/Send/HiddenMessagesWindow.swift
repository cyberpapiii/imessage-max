import AppKit
import ApplicationServices

/// The window of a private copy of Messages, on a desktop that is not showing.
///
/// Messages takes keys only while it believes it is active, and activating a
/// hidden Messages puts its window on screen. So its process is assigned to a
/// desktop nobody is looking at first. The user can still come to that
/// desktop, so the copy is launched with its window in the corner of the
/// screen, where a sliver of it would show. The full account is in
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
    private let app: AXUIElement
    /// `AXWindows` is empty while the window is on a desktop that is not
    /// showing, but an element taken earlier keeps working.
    private var window: AXUIElement?
    private var bodyField: AXUIElement?
    private var parked: UInt64?
    private var number: UInt32?
    private let userCame: () -> Void
    private var hasKeyboard = false
    /// The last walk through the window was cut short.
    private var stalled = false

    /// `userCame` runs when the user has clicked the copy and it hid from them.
    init(server: WindowServer, pid: pid_t, userCame: @escaping () -> Void = {}) {
        self.server = server
        self.userCame = userCame
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        // Set on the app alone, it would not cover the windows inside it.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.answerTimeout)
    }

    // MARK: - Out of sight and back

    func open() throws(GroupStartProblem) {
        setHidden(true)
        // The window server can still call it frontmost right after `close`.
        guard waitUntil(2, { self.isHidden && !self.server.isFrontmost(self.pid) }) else { throw .messagesInUse }
        // A copy that has just started lists its window once it has one.
        guard waitUntil(5, { !self.windows().isEmpty }) else { throw .windowNotFound }
        let windows = windows()
        window = windows.first { messageBox(in: $0) != nil } ?? windows.first
        guard !stalled else { throw .notAnswering }
        number = window.flatMap(server.windowNumber)
        let desktops = server.desktops()
        guard let desktop = desktops.spare else { throw .noSpareDesktop }
        guard let display = desktops.bounds(ofDisplayWith: desktop) else { throw .windowNotFound }
        server.assign(pid, to: desktop)
        parked = desktop
        // A window that was never on screen is on no desktop yet.
        guard waitUntil(2, { self.isHidden && !self.hasStrayed }) else {
            close()
            throw .windowNotFound
        }
        setHidden(false)
        guard waitUntil(2, { self.hasStrayed || self.isTuckedAway(on: display) }), !hasStrayed else {
            Log.warning("The private copy's window did not open in the corner of a desktop that is not showing")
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
        parked = nil
        let isInFront = server.isFrontmost(pid)
        if hasKeyboard, !isInFront, let number { server.setKeyWindow(number, of: pid, false) }
        hasKeyboard = false
        setHidden(true)
        if isInFront { userCame() }
    }

    func isDisturbed() -> Bool {
        if server.isFrontmost(pid) || hasStrayed { return true }
        guard let parked else { return false }
        return server.desktops().showing.contains(parked)
    }

    /// The window is on another desktop than the one it was assigned to.
    private var hasStrayed: Bool {
        guard let parked, let desktop = number.flatMap(server.desktop(ofWindow:)) else { return false }
        return desktop != parked
    }

    private func isTuckedAway(on display: CGRect) -> Bool {
        guard !isHidden, let number, server.desktop(ofWindow: number) == parked,
              let bounds = server.bounds(ofWindow: number)
        else { return false }
        return bounds.intersection(display).width <= 2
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
