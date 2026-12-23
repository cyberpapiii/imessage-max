import ApplicationServices
import IMessageMaxContract

/// Accessibility lets iMessage Max fill in a new group in Messages. Nothing
/// else needs it.
enum AccessibilityPermission {
    /// From macOS 27.3 the user allows each controlled app on its own, and one
    /// they have not set to Always makes macOS ask again and again. A plain
    /// trust check is already true then, so ask about Messages by name.
    /// Looked up at run time, because the SDK on CI is older.
    private static let targetOption: String? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "kAXTrustedCheckOptionTargetBundleIdentifier")
        else { return nil }
        return symbol.load(as: CFString.self) as String
    }()

    /// With `prompt`, macOS lists iMessage Max under Accessibility and shows
    /// its own dialog. It returns at once, so the grant shows in a later check.
    static func status(prompt: Bool = false) -> (ok: Bool, status: PermissionStatus) {
        var options: [String: Any] = ["AXTrustedCheckOptionPrompt": prompt]
        if let targetOption { options[targetOption] = MessagesLauncher.bundleID }
        let granted = AXIsProcessTrustedWithOptions(options as CFDictionary)
        return (granted, granted ? .authorized : .notDetermined)
    }
}
