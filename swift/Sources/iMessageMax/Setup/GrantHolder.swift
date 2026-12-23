import Foundation
import IMessageMaxContract

/// Who holds this process's privacy grants. macOS charges a helper inside
/// an app bundle to that app, so its fixes name a permission in the app, not commands.
enum GrantHolder: Equatable {
    case app(String)
    case executable(String)

    static var current: GrantHolder {
        GrantHolder(executable: Bundle.main.executablePath ?? CommandLine.arguments.first ?? ServiceDefaults.executableName)
    }

    init(executable: String) {
        let suffix = "/" + ServiceDefaults.helperBundlePath
        let app = executable.dropLast(suffix.count)
        if executable.hasSuffix(suffix), app.hasSuffix(".app") {
            self = .app((String(app) as NSString).abbreviatingWithTildeInPath)
        } else {
            self = .executable((executable as NSString).abbreviatingWithTildeInPath)
        }
    }

    var path: String {
        switch self {
        case .app(let path), .executable(let path): path
        }
    }
}
