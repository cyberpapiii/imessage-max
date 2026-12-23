import IMessageMaxContract

/// nil when the server has no account check to run.
typealias IMessageAccountProbe = @Sendable () async -> IMessageAccountStatus?

extension IMessageAccountStatus {
    /// Messages has nothing to send through.
    var blocksSending: Bool { [.signedOut, .disabled, .noAccount].contains(self) }

    var capability: Capability {
        switch self {
        case .signedIn:
            return Capability(state: .supported, detail: rawValue)
        case .connecting:
            return Capability(
                state: .degraded,
                note: "iMessage is still connecting. Sends may wait until it connects. Run diagnose again in a minute.",
                detail: rawValue)
        case .signedOut:
            return Capability(
                state: .degraded,
                note: "Messages has an iMessage account turned on, but it is not connected: it is signed out, "
                    + "or this Mac is offline. Messages does not deliver sends until it connects.",
                fix: SetupFix.iMessageSignIn, detail: rawValue)
        case .disabled:
            return Capability(
                state: .degraded,
                note: "The iMessage account is turned off in Messages. A send to someone new stops before reaching "
                    + "Messages, and Messages cannot deliver to existing iMessage chats.",
                fix: SetupFix.iMessageSignIn, detail: rawValue)
        case .noAccount:
            return Capability(
                state: .degraded,
                note: "Messages has no iMessage account. A send to someone new stops before reaching Messages, "
                    + "and Messages cannot deliver to existing iMessage chats.",
                fix: SetupFix.iMessageSignIn, detail: rawValue)
        case .smsOnly:
            return Capability(
                state: .degraded,
                note: "No iMessage account is turned on, but SMS through the paired iPhone is. Sends to phone "
                    + "numbers and existing SMS chats go out as SMS. Email addresses and iMessage chats cannot be reached.",
                fix: SetupFix.iMessageSignIn, detail: rawValue)
        case .messagesNotRunning:
            return Capability(
                state: .unverified,
                note: "Messages is not running, so diagnose did not check the iMessage account. A send starts "
                    + "Messages hidden; diagnose checks the account while Messages runs.",
                detail: rawValue)
        case .messagesNotResponding:
            return Capability(
                state: .unverified,
                note: "Messages did not list its accounts within 2 s. It may still be starting. Run diagnose again in a moment.",
                detail: rawValue)
        case .notChecked:
            return Capability(
                state: .unverified,
                note: "Diagnose reads the account through Automation for Messages, which is not available. See perm_automation.",
                detail: rawValue)
        default:
            return Capability(
                state: .unverified,
                note: "The iMessage account check failed. The server log has the reason.",
                detail: rawValue)
        }
    }
}
