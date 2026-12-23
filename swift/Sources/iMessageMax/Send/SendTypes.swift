import Foundation
import IMessageMaxContract

enum SendPayload: Sendable, Equatable {
    case text(String)
    case file(path: String)

    enum BuildResult {
        case success([SendPayload])
        case failure(String)
    }

    static func build(
        text: String?,
        filePaths: [String]?
    ) -> BuildResult {
        var payloads: [SendPayload] = []

        // osascript takes these as arguments, and Process.run aborts the
        // helper on an argument that holds NUL.
        if text.map(Osascript.containsNUL) == true || (filePaths ?? []).contains(where: Osascript.containsNUL) {
            return .failure(Osascript.nulRejection)
        }

        if let filePaths, !filePaths.isEmpty {
            for path in filePaths where !path.isEmpty {
                payloads.append(.file(path: path))
            }
        }

        if let text, !text.isEmpty {
            guard text.count <= 20_000 else {
                return .failure("Message too long (max 20,000 chars)")
            }
            payloads.append(.text(text))
        }

        guard !payloads.isEmpty else {
            return .failure("At least one of 'text' or 'file_paths' must be provided")
        }

        return .success(payloads)
    }

    var clientDescription: String {
        switch self {
        case .text: return "text message"
        case .file(let path): return "file '\((path as NSString).lastPathComponent)'"
        }
    }
}

enum SendTarget: Sendable, Equatable {
    case participant(handle: String)
    case chat(guid: String, chatId: Int64)

    var chatId: Int64? {
        switch self {
        case .participant: return nil
        case .chat(_, let chatId): return chatId
        }
    }

    var scriptArgument: String {
        switch self {
        case .participant(let handle): return handle
        case .chat(let guid, _): return guid
        }
    }

    var scriptKind: SendScript.TargetKind {
        switch self {
        case .participant: return .participant
        case .chat: return .chat
        }
    }

    var missingTargetError: SendError {
        switch self {
        case .participant(let handle): return .recipientNotFound(handle)
        case .chat(let guid, _): return .chatNotFound(guid)
        }
    }

    var validationError: SendError? {
        switch self {
        case .participant(let handle):
            if Osascript.containsNUL(handle) { return .invalidParams(Osascript.nulRejection) }
            return handle.count > 100 ? .invalidParams("Recipient too long") : nil
        case .chat(let guid, _):
            if Osascript.containsNUL(guid) { return .invalidParams(Osascript.nulRejection) }
            return guid.isEmpty ? .invalidParams("Chat guid is required") : nil
        }
    }
}

enum SendError: LocalizedError {
    case automationPermissionRequired(PermissionStatus)
    case accessibilityPermissionRequired
    case groupNotStarted(GroupStartProblem)
    case messagesAppUnavailable
    case noSendingAccount
    case recipientNotFound(String)
    case chatNotFound(String)
    case fileNotFound(String)
    case transferPending(String)
    case transferFailed(String)
    case transferStatusUnknown(String)
    case timeout
    case failed(String)
    case invalidParams(String)

    var errorDescription: String? {
        switch self {
        case .automationPermissionRequired(let status):
            return "iMessage Max needs Automation permission for Messages.app. "
                + (SetupFix.automation(status, holder: .current) ?? "Run diagnose for the fix.")
        case .accessibilityPermissionRequired:
            return "iMessage Max needs Accessibility to start a new group. " + SetupFix.accessibility(holder: .current)
        case .groupNotStarted(let problem):
            return problem.message
        case .messagesAppUnavailable:
            // No "try again": after the send began, this error does not say
            // whether the message went out. retry_safe does.
            return "Messages.app is not responding."
        case .noSendingAccount:
            return "Nothing was sent: no iMessage account is turned on in Messages on this Mac. "
                + SetupFix.iMessageSignIn
        case .recipientNotFound(let recipient):
            return "Could not find recipient '\(recipient)' in Messages.app."
        case .chatNotFound(let guid):
            return "Could not find chat '\(guid)' in Messages.app."
        case .fileNotFound(let path):
            return "Could not read file at '\(path)'."
        case .transferPending(let filename):
            return "Messages accepted '\(filename)', but the transfer is still pending, so its delivery is not confirmed yet."
        case .transferFailed(let filename):
            return "Messages created a transfer for '\(filename)', but the transfer failed."
        case .transferStatusUnknown(let filename):
            return "Messages accepted '\(filename)', but the tool could not get a reliable transfer status."
        case .timeout:
            return "Send operation timed out. Messages.app may be unresponsive."
        case .failed(let message):
            return "Send failed: \(message)"
        case .invalidParams(let message):
            return message
        }
    }

    var isSoftTransferOutcome: Bool {
        switch self {
        case .transferPending, .transferStatusUnknown: return true
        default: return false
        }
    }
}

enum DeliveryDisposition: String, CaseIterable, Sendable, Encodable, Equatable {
    case completed
    case notStarted = "not_started"
    case mayHaveCompleted = "may_have_completed"

    var retrySafe: Bool { self == .notStarted }
}

struct SendFailure: Error, Sendable {
    let error: SendError
    let disposition: DeliveryDisposition

    init(_ error: SendError, disposition: DeliveryDisposition) {
        self.error = error
        self.disposition = disposition
    }
}
