import Foundation
import IMessageMaxContract

enum ContactsAccessPolicy: Equatable, Sendable {
    case requestIfNeeded
    case skipIfNotDetermined

    typealias Override = ContactsPolicyOption

    static let environmentKey = "IMESSAGE_MAX_CONTACTS_POLICY"

    static func resolve(flag: Override, environment: [String: String], isTTY: Bool) -> ContactsAccessPolicy {
        let policy = flag == .auto ? environment[environmentKey].flatMap(Override.init(rawValue:)) ?? .auto : flag
        switch policy {
        case .request: return .requestIfNeeded
        case .skip: return .skipIfNotDetermined
        case .auto: return isTTY ? .requestIfNeeded : .skipIfNotDetermined
        }
    }

    static var stdinIsTTY: Bool { isatty(STDIN_FILENO) != 0 }
}
