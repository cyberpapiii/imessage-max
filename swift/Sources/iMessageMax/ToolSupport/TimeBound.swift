import Foundation

extension AppleTime {
    /// The time-bound forms parse accepts, for tool descriptions.
    static let boundFormats = "ISO 8601 like \"2026-01-15T10:30:00Z\", relative like \"30min\", \"24h\", \"7d\", \"2w\" or \"3mo\", or natural like \"yesterday\", \"last tuesday\" or \"2 weeks ago\""

    /// Checks a time-bound tool argument at the tool boundary, so the queries
    /// behind it can parse it without a failure path. A value that does not
    /// parse is a validation error, never a silently dropped filter.
    static func checkedBound(_ input: String?, name: String) throws -> String? {
        guard let input else { return nil }
        if parse(input) != nil { return input }
        if let match = input.wholeMatch(of: /(\d+)m/) {
            // Server output writes "5m ago" for minutes, so a bare m is ambiguous.
            throw ToolFailure("validation_error", "\(name) \"\(input)\" is ambiguous. Use \"\(match.1)min\" for minutes or \"\(match.1)mo\" for months.")
        }
        throw ToolFailure("validation_error", "\(name) \"\(input)\" is not a time. Use \(boundFormats).")
    }
}
