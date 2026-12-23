import Foundation
import IMessageMaxContract

enum SetupFix {
    private static func openStep(_ step: SetupStep) -> String {
        "Open iMessage Max and turn on \(step.title)."
    }

    /// The grant reaches only a new helper process, and the app restarts the
    /// helper itself when it opens again.
    static let appRechecks = "Then open iMessage Max again: it restarts its helper and checks by itself."

    static func fullDiskAccess(holder: GrantHolder = .current) -> String {
        switch holder {
        case .app(let app):
            return openStep(.fullDiskAccess)
                + " Then turn on iMessage Max (\(app)) in System Settings -> Privacy & Security -> "
                + "Full Disk Access. If it is already on there, turn it off and on again: "
                + "a grant made for an older copy of the app looks present but does not work. "
                + appRechecks
        case .executable(let executable):
            return "Full Disk Access is missing for the process reading chat.db (\(executable)). "
                + "1) System Settings -> Privacy & Security -> Full Disk Access -> add and turn on "
                + "this executable, or the app that launches it. "
                + "2) If it is already listed, toggle it off and on: a grant bound to an older "
                + "code signature looks present but does not work. "
                + "3) The grant applies only to newly launched processes; relaunch this server, "
                + "or reconnect the MCP client for stdio."
        }
    }

    static func missingUsageDescription(holder: GrantHolder) -> String {
        switch holder {
        case .app:
            "This copy of iMessage Max has no Contacts usage description, so macOS cannot ask for "
                + "or record a Contacts grant. Download iMessage Max again and replace this copy."
        case .executable:
            "This executable was built without its embedded Info.plist, so macOS cannot ask for "
                + "or record a Contacts grant for it. Use the helper inside iMessage Max instead. "
                + openStep(.contacts)
        }
    }

    static func contactsNotRequested(holder: GrantHolder) -> String {
        switch holder {
        case .app:
            openStep(.contacts) + " The app asks macOS for Contacts on the helper's behalf, "
                + "because macOS does not let the helper ask on its own."
        case .executable(let executable):
            "This process (\(executable)) runs headless, so it did not ask for Contacts "
                + "access, and System Settings cannot add it to Contacts by hand. Use the helper "
                + "inside iMessage Max instead. " + openStep(.contacts)
        }
    }

    static func contactsDenied(holder: GrantHolder) -> String {
        switch holder {
        case .app:
            openStep(.contacts)
                + " Then turn on iMessage Max in System Settings -> Privacy & Security -> Contacts. "
                + appRechecks
        case .executable(let executable):
            "Grant Contacts access: System Settings -> Privacy & Security -> Contacts -> "
                + "turn on imessage-max (\(executable)). If it is not listed, macOS never "
                + "recorded a request from it. Use the helper inside iMessage Max instead. "
                + openStep(.contacts)
        }
    }

    /// The step for an Automation answer that stops sends, or nil for one
    /// that names no missing grant.
    static func automation(_ status: PermissionStatus, holder: GrantHolder) -> String? {
        switch status {
        case .denied: automationDenied(holder: holder)
        case .notDetermined: automationNotDetermined(holder: holder)
        default: nil
        }
    }

    private static func automationDenied(holder: GrantHolder) -> String {
        switch holder {
        case .app:
            openStep(.automation)
                + " Then turn on Messages under iMessage Max in System Settings -> "
                + "Privacy & Security -> Automation."
        case .executable(let executable):
            "Grant Automation access: System Settings -> Privacy & Security -> Automation -> "
                + "turn on Messages under the app that launches this server, or under "
                + "imessage-max (\(executable)) when it runs on its own."
        }
    }

    /// Automation was never asked for. The helper never asks during a send,
    /// because nobody may be at the screen to answer, so the person sets it
    /// up once in the app, which asks while they watch.
    private static func automationNotDetermined(holder: GrantHolder) -> String {
        switch holder {
        case .app:
            openStep(.automation)
                + " macOS asks once, on this Mac's screen; click OK. Until then sends stop before "
                + "reaching Messages."
        case .executable(let executable):
            "macOS has not asked about Automation for Messages yet, and this process "
                + "(\(executable)) does not ask while nobody may be at the screen. Use the helper "
                + "inside iMessage Max instead. " + openStep(.automation)
        }
    }

    static func accessibility(holder: GrantHolder) -> String {
        let always = "If macOS lists the apps it may control, set Messages to Always."
        switch holder {
        case .app:
            return openStep(.accessibility)
                + " Then turn on iMessage Max in System Settings -> Privacy & Security -> Accessibility. " + always
        case .executable(let executable):
            return "Turn on the app that launches this server, or imessage-max (\(executable)) when it runs on "
                + "its own, in System Settings -> Privacy & Security -> Accessibility. " + always
        }
    }

    /// Messages runs hidden, so on a headless Mac someone has to look at it
    /// over Screen Sharing.
    static let iMessageSignIn =
        "Open Messages on this Mac (over Screen Sharing on a headless Mac), choose Messages -> "
        + "Settings -> iMessage, sign in with the Apple Account the assistant should use, and turn on "
        + "Enable this account."
}
