import Foundation

struct ChatSummary: Codable {
    let id: String
    let name: String
    let group: Bool?
    let participantCount: Int
    let participantsPreview: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case group
        case participantCount = "participant_count"
        case participantsPreview = "participants_preview"
    }
}

struct ChatReference: Codable {
    let id: String
    let name: String
}

struct LastMessageSummary: Codable {
    let from: String
    let text: String
    let ago: String?
    let ts: String?
    var linkTitle: String? = nil
    var mentionsMe: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case from, text, ago, ts
        case linkTitle = "link_title"
        case mentionsMe = "mentions_me"
    }
}

struct ChatParticipant: Codable {
    let name: String
    let handle: String
}

struct MatchInfo: Codable {
    let type: String
    var matchedIn: [String]? = nil
    var linkURL: String? = nil
    var excerpt: String? = nil
    var messageId: String? = nil
    var linkTitle: String? = nil

    enum CodingKeys: String, CodingKey {
        case type, excerpt
        case matchedIn = "matched_in"
        case linkURL = "link_url"
        case messageId = "message_id"
        case linkTitle = "link_title"
    }
}

struct SharedAttachmentSummary: Codable {
    let id: String
    let type: AttachmentType
    let name: String?
    let available: Bool
    let sizeHuman: String?

    enum CodingKeys: String, CodingKey {
        case id, type, name, available
        case sizeHuman = "size_human"
    }
}

struct SharedMessageItem: Codable {
    let messageId: String
    let chat: ChatReference
    let from: String
    let messagePreview: String?
    let linkTitle: String?
    let mentionsMe: Bool?
    let sharedSummary: String
    let ts: String?
    let ago: String?
    let attachments: [SharedAttachmentSummary]

    enum CodingKeys: String, CodingKey {
        case chat, from, ts, ago, attachments
        case messageId = "message_id"
        case linkTitle = "link_title"
        case mentionsMe = "mentions_me"
        case messagePreview = "message_preview"
        case sharedSummary = "shared_summary"
    }
}

struct ChatDetailsIdentity: Codable {
    let guid: String?
    let explicitName: String?
    let isNamed: Bool
    let aliases: [String]

    enum CodingKeys: String, CodingKey {
        case guid
        case explicitName = "explicit_name"
        case isNamed = "is_named"
        case aliases
    }
}

struct ChatDetailsState: Codable {
    let unreadCount: Int
    let awaitingReply: Bool?
    let firstActivity: String?
    let lastActivity: String?

    enum CodingKeys: String, CodingKey {
        case unreadCount = "unread_count"
        case awaitingReply = "awaiting_reply"
        case firstActivity = "first_activity"
        case lastActivity = "last_activity"
    }
}
