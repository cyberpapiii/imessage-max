import Foundation

/// Why no new group was started. Every case but `notAcknowledged` means
/// nothing was sent.
enum GroupStartProblem: Error, Equatable {
    case macOSUnsupported
    case messagesInUse
    case noSpareDesktop
    case windowNotFound
    case notAnswering
    case recipientsDiffer
    case notReachable([String])
    case textDiffers
    case keysNotReceived
    case cancelled
    /// Return was pressed and the text is still in the box.
    case notAcknowledged

    var message: String {
        switch self {
        case .macOSUnsupported:
            "This version of macOS lacks something iMessage Max needs to start a group out of sight. Start the group in Messages, then send to it."
        case .messagesInUse:
            "You came to the desktop iMessage Max was using, more than once, so it stopped. Try again."
        case .noSpareDesktop:
            "iMessage Max starts a group on a desktop that is not showing, and this Mac has only one. Add a desktop in Mission Control, then try again."
        case .windowNotFound:
            "Messages did not open a new message in time."
        case .notAnswering:
            "Messages did not answer in time."
        case .recipientsDiffer:
            "Messages did not show exactly the people asked for."
        case .notReachable(let handles):
            "Messages cannot reach \(handles.joined(separator: " or ")) from this Mac. Check the address, or use another number or email for them."
        case .textDiffers:
            "Messages did not show the text exactly as given."
        case .keysNotReceived:
            "Messages did not accept typing in the background."
        case .cancelled:
            "The call was cancelled before anything was sent."
        case .notAcknowledged:
            "Messages did not take the message after Return was pressed."
        }
    }
}

/// One person in the draft's To field, read from the chip's accessibility
/// description: "<name or formatted number>, <address>", with Messages' own
/// words after the address when it cannot reach it ("Not registered").
struct DraftRecipient: Equatable {
    let handle: String
    let unreachable: Bool

    /// nil when the chip is for none of `handles`.
    init?(description: String, among handles: [String]) {
        let parts = description.components(separatedBy: ", ")
        for (index, part) in parts.enumerated().reversed() {
            guard let handle = handles.first(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) else { continue }
            self.handle = handle
            unreachable = index < parts.count - 1
            return
        }
        return nil
    }
}

enum GroupDraft {
    /// Fills in the people and the text of a new message.
    static func link(handles: [String], text: String) -> String {
        "imessage:open?addresses=\(handles.map(escaped).joined(separator: ","))&body=\(escaped(text))"
    }

    private static let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

    private static func escaped(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    }
}

/// A Messages window that is live but on no screen.
protocol DraftWindow: AnyObject {
    /// Puts the window where nobody sees it.
    func open() throws(GroupStartProblem)
    func load(_ link: String) throws(GroupStartProblem)
    /// The descriptions of the people in the To field.
    func recipients() -> [String]
    /// nil when there is no message box.
    func body() -> String?
    /// The user came to Messages or to its desktop, so the draft must stop.
    func isDisturbed() -> Bool
    func takeKeyboard()
    /// Types one letter at the end of the box.
    func typeLetter()
    func deleteLetter()
    func pressReturn()
    func clearBody()
    /// Hides it again. Always called after `open` returned.
    func close()
    func pause(_ seconds: Double)
}

/// Starts a group in a window nobody sees. Return is the one step that cannot
/// be undone, so it comes only after Messages has shown exactly these people
/// and this text, twice, and has taken a typed letter.
struct GroupStart {
    struct Times {
        /// Messages looks up each address, and marks one it cannot reach,
        /// within about 0.3 s. A slow connection takes longer.
        var settle = 2.0
        var load = 8.0
        var key = 1.5
        var send = 5.0
    }

    let window: any DraftWindow
    var isCancelled: () -> Bool = { false }
    var willPressReturn: () -> Void = {}
    var times = Times()

    /// Starts over when the user came to the desktop in use. `messagesInUse`
    /// always means Return was not pressed. Each try needs a window of its own:
    /// macOS moves one that is shown a second time fully onto the screen.
    static func avoidingTheUser(attempts: Int = 3, _ attempt: () throws(GroupStartProblem) -> Void) throws(GroupStartProblem) {
        for number in 1...attempts {
            do throws(GroupStartProblem) {
                return try attempt()
            } catch where error == .messagesInUse && number < attempts {
                continue
            }
        }
    }

    func run(handles: [String], text: String) throws(GroupStartProblem) {
        try window.open()
        defer { window.close() }
        try window.load(GroupDraft.link(handles: handles, text: text))
        do throws(GroupStartProblem) {
            try compose(handles: handles, text: text)
        } catch {
            discard(handles: handles, text: text)
            throw error
        }
        willPressReturn()
        window.pressReturn()
        guard try wait(times.send, undisturbed: false, until: {
            // An unreadable box says nothing about the message.
            window.body().map { $0 != text } ?? false
        }) else {
            discard(handles: handles, text: text)
            throw .notAcknowledged
        }
    }

    /// Empties the box if it holds this message. Before the link arrives the
    /// box still shows the conversation Messages had open, perhaps with a
    /// saved draft of the user's.
    private func discard(handles: [String], text: String) {
        guard let body = window.body(), !body.isEmpty else { return }
        let people = window.recipients().compactMap { DraftRecipient(description: $0, among: handles) }
        if body == text || !people.isEmpty { window.clearBody() }
    }

    private func compose(handles: [String], text: String) throws(GroupStartProblem) {
        guard try wait(times.load, until: { window.body() == text }) else {
            throw window.body() == nil ? .windowNotFound : .textDiffers
        }
        guard try wait(times.load, until: { shows(handles) }) else { throw .recipientsDiffer }
        window.takeKeyboard()
        window.typeLetter()
        guard try wait(times.key, until: { window.body()?.count == text.count + 1 }) else { throw .keysNotReceived }
        window.deleteLetter()
        guard try wait(times.key, until: { window.body() == text }) else { throw .textDiffers }
        _ = try wait(times.settle, until: { false })
        let people = window.recipients()
        let unreachable = people.compactMap { DraftRecipient(description: $0, among: handles) }.filter(\.unreachable)
        guard unreachable.isEmpty else { throw .notReachable(unreachable.map(\.handle)) }
        guard shows(handles) else { throw .recipientsDiffer }
        guard window.body() == text else { throw .textDiffers }
        guard !window.isDisturbed() else { throw .messagesInUse }
    }

    private func shows(_ handles: [String]) -> Bool {
        let chips = window.recipients()
        return chips.count == handles.count
            && Set(chips.compactMap { DraftRecipient(description: $0, among: handles)?.handle }) == Set(handles)
    }

    private func wait(
        _ seconds: Double, undisturbed: Bool = true, until done: () -> Bool
    ) throws(GroupStartProblem) -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        repeat {
            if undisturbed {
                if window.isDisturbed() { throw .messagesInUse }
                if isCancelled() { throw .cancelled }
            }
            if done() { return true }
            window.pause(0.03)
        } while ContinuousClock.now < deadline
        return done()
    }
}
