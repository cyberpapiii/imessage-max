import Foundation

/// A tapback's `associated_message_type`. Removing a tapback writes a new
/// row whose type is the tapback's plus 1000 (3000-3007).
///
/// Live chat.db also has types 4000 and 4001. Their meaning is unknown, so
/// this code treats them as neither tapbacks nor removals.
enum ReactionType: Int, CaseIterable {
    case loved = 2000
    case liked = 2001
    case disliked = 2002
    case laughed = 2003
    case emphasized = 2004
    case questioned = 2005
    case customEmoji = 2006
    case sticker = 2007

    static let removalOffset = 1000

    static let types = allCases.map(\.rawValue).min()!...allCases.map(\.rawValue).max()!
    static let removalTypes = (types.lowerBound + removalOffset)...(types.upperBound + removalOffset)

    static func removed(by type: Int) -> ReactionType? {
        removalTypes.contains(type) ? ReactionType(rawValue: type - removalOffset) : nil
    }

    var emoji: String {
        switch self {
        case .loved: return "❤️"
        case .liked: return "👍"
        case .disliked: return "👎"
        case .laughed: return "😂"
        case .emphasized: return "‼️"
        case .questioned: return "❓"
        case .customEmoji: return "?"
        case .sticker: return "🩵 sticker"
        }
    }

    func token(customEmoji: String?) -> String {
        self == .customEmoji ? customEmoji ?? emoji : emoji
    }
}

/// Older rows use a bare GUID for the main part. A link preview (bp:) is
/// distinct from both that part and any numbered attachment. Messages writes
/// `p:-1/` or `p:a/` for a reaction to the whole message.
enum ReactionPart: Hashable {
    case numbered(Int), balloon, whole

    var index: Int? {
        if case .numbered(let index) = self { return index }
        return nil
    }

    init(_ reference: String) {
        if reference.hasPrefix("bp:") {
            self = .balloon
        } else if reference.hasPrefix("p:"), let slash = reference.firstIndex(of: "/") {
            let number = Int(reference[..<slash].dropFirst(2)) ?? -1
            self = number >= 0 ? .numbered(number) : .whole
        } else {
            self = .numbered(0)
        }
    }
}
