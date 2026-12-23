import Foundation
import MCP

extension AppleTime {
    /// The time-bound forms parse accepts, for tool descriptions.
    static let boundFormats = "ISO 8601 like \"2026-01-15T10:30:00Z\", relative like \"30min\", \"24h\", \"7d\", \"2w\" or \"3mo\", or natural like \"yesterday\", \"last tuesday\" or \"2 weeks ago\""

    /// Reads a time-bound argument. A value that is not a time is a
    /// validation error, never a silently dropped filter.
    static func bound(_ arguments: [String: Value]?, _ name: String) throws -> Int64? {
        guard let value = arguments?[name], !value.isNull else { return nil }
        guard let input = value.stringValue else {
            throw ToolFailure("validation_error", "\(name) must be a string. Use \(boundFormats).")
        }
        if let bound = parse(input) { return bound }
        if let match = input.wholeMatch(of: /(\d+)m/) {
            // Server output writes "5m ago" for minutes, so a bare m is ambiguous.
            throw ToolFailure("validation_error", "\(name) \"\(input)\" is ambiguous. Use \"\(match.1)min\" for minutes or \"\(match.1)mo\" for months.")
        }
        throw ToolFailure("validation_error", "\(name) \"\(input)\" is not a time. Use \(boundFormats).")
    }
}
