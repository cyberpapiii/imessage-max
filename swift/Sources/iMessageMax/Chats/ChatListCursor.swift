import Foundation

struct ChatListCursor: Equatable {
    let primary: Int64
    let secondary: Int64?
    let chatId: Int64

    static func encode(primary: Int64?, secondary: Int64?, chatId: Int64) -> String? {
        guard let primary else { return nil }
        if let secondary {
            return "\(primary):\(secondary):\(chatId)"
        }
        return "\(primary):\(chatId)"
    }

    static func decode(_ raw: String) -> ChatListCursor? {
        if raw.hasPrefix("n:") { return nil }
        let parts = raw.split(separator: ":")
        if parts.count == 2,
           let primary = Int64(parts[0]),
           let chatId = Int64(parts[1]) {
            return ChatListCursor(primary: primary, secondary: nil, chatId: chatId)
        }
        if parts.count == 3,
           let primary = Int64(parts[0]),
           let secondary = Int64(parts[1]),
           let chatId = Int64(parts[2]) {
            return ChatListCursor(primary: primary, secondary: secondary, chatId: chatId)
        }
        return nil
    }

    static func encodeName(name: String, chatId: Int64) -> String {
        "n:\(name):\(chatId)"
    }

    static func decodeName(_ raw: String) -> (name: String, chatId: Int64)? {
        guard raw.hasPrefix("n:") else { return nil }
        let body = String(raw.dropFirst(2))
        guard let colon = body.lastIndex(of: ":") else { return nil }
        let name = String(body[..<colon])
        let idPart = String(body[body.index(after: colon)...])
        guard let chatId = Int64(idPart) else { return nil }
        return (name, chatId)
    }
}
