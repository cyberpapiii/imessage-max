import Foundation

struct SenderLabels {
    enum Missing {
        case handle
        case label(String)
    }

    let me: String
    let noHandle: String
    let names: [String: String]
    var missingSender: Missing = .handle
    var missingReactor: Missing = .handle

    func sender(_ message: MessageRecord) -> String {
        if message.isFromMe { return me }
        guard let handle = message.senderHandle else { return noHandle }
        return name(handle, missing: missingSender)
    }

    func reactor(_ handle: String?) -> String {
        guard let handle else { return me }
        return name(handle, missing: missingReactor)
    }

    private func name(_ handle: String, missing: Missing) -> String {
        if let name = names[handle] { return name }
        switch missing {
        case .handle: return handle
        case .label(let label): return label
        }
    }

    static func displayNames(
        me: String,
        unknown: String,
        for messages: [MessageRecord],
        annotations: MessageAnnotations = .none,
        resolver: ContactResolver
    ) async -> SenderLabels {
        var handles = messages.compactMap(\.senderHandle)
        for message in messages {
            handles += (annotations.reactions[message.guid] ?? []).compactMap(\.fromHandle)
        }
        return SenderLabels(
            me: me,
            noHandle: unknown,
            names: await displayNames(handles, resolver: resolver)
        )
    }

    static func displayNames(_ handles: [String], resolver: ContactResolver) async -> [String: String] {
        var names: [String: String] = [:]
        for handle in handles where names[handle] == nil {
            names[handle] = IdentityDisplayFormatter.displayName(handle: handle, contactName: await resolver.resolve(handle))
        }
        return names
    }
}

struct RenderedMessage {
    let receipt: MessageReceipt?
    let id: String
    let rowid: Int64
    let from: String
    let text: String?
    let ts: String?
    let ago: String?
    let reactions: [String]?
    let attachmentReactions: [String: [String]]?
    let replyTo: String?
    let replyToAttachment: String?
    let replyCount: Int?
    let effect: String?
    let subject: String?
    let linkTitle: String?
    let mentionsMe: Bool?
    let edited: Bool?
    let unsent: Bool?
    let event: GroupEvent?
    let attachments: [MessageAttachmentSummary]?
    let links: [String]?
}

struct MessageAttachmentSummary: Encodable {
    let id: String
    let type: String
    let filename: String?
    let size: Int?

    init(_ attachment: MessageAnnotations.Attachment) {
        id = AttachmentIdentifier.format(attachment.id)
        type = AttachmentType.from(mimeType: attachment.mimeType, uti: attachment.uti).rawValue
        filename = attachment.filename?.components(separatedBy: "/").last
        size = attachment.totalBytes
    }
}

struct MessageRenderer {
    let annotations: MessageAnnotations
    let labels: SenderLabels
    var eventNames: [String: String] = [:]

    static let maxLinks = 10

    static func eventNames(for messages: [MessageRecord], resolver: ContactResolver) async -> [String: String] {
        await SenderLabels.displayNames(messages.compactMap(\.otherHandle), resolver: resolver)
    }

    func render(_ message: MessageRecord) -> RenderedMessage {
        let date = AppleTime.toDate(message.date)
        let attachments = (annotations.attachments[message.id] ?? []).map(MessageAttachmentSummary.init)
        let links = Array((message.text.map(Self.links(in:)) ?? []).prefix(Self.maxLinks))
        return RenderedMessage(
            receipt: annotations.receipts[message.id],
            id: MessageIdentifier.format(message.id),
            rowid: message.id,
            from: labels.sender(message),
            text: message.text,
            ts: TimeUtils.formatISO(date),
            ago: TimeUtils.formatCompactRelative(date),
            reactions: Self.reactions(annotations.reactions[message.guid] ?? [], labels: labels),
            attachmentReactions: attachmentReactions(message),
            replyTo: annotations.replyTo(message),
            replyToAttachment: annotations.replyToAttachment(message),
            replyCount: annotations.replyCount(message),
            effect: message.effect,
            subject: message.subject,
            linkTitle: message.preview?.shortTitle,
            mentionsMe: message.mentionsMe,
            edited: message.edit == .edited ? true : nil,
            unsent: message.edit == .unsent ? true : nil,
            event: GroupEvent.classify(
                itemType: message.itemType,
                groupActionType: message.groupActionType,
                groupTitle: message.groupTitle,
                otherHandleName: message.otherHandle.flatMap { eventNames[$0] }
            ),
            attachments: attachments.isEmpty ? nil : attachments,
            links: links.isEmpty ? nil : links
        )
    }

    /// The reactions that are to one file of a message with several parts.
    private func attachmentReactions(_ message: MessageRecord) -> [String: [String]]? {
        guard let files = annotations.attachmentByPart[message.guid] else { return nil }
        let byFile = Dictionary(grouping: annotations.reactions[message.guid] ?? []) { $0.part.index.flatMap { files[$0] } }
        var named: [String: [String]] = [:]
        for case (let file?, let rows) in byFile {
            named[AttachmentIdentifier.format(file)] = Self.reactions(rows, labels: labels)
        }
        return named.isEmpty ? nil : named
    }

    static func reactions(
        _ rows: [MessageAnnotations.Reaction],
        labels: SenderLabels
    ) -> [String]? {
        let strings = standing(rows).compactMap { reaction -> String? in
            guard let type = ReactionType(rawValue: reaction.type) else { return nil }
            let name = reaction.isFromMe ? labels.me : reaction.fromHandle.map(labels.reactor) ?? labels.noHandle
            return "\(type.token(customEmoji: reaction.emoji)) \(name)"
        }
        return strings.isEmpty ? nil : strings
    }

    static func standing(_ rows: [MessageAnnotations.Reaction]) -> [MessageAnnotations.Reaction] {
        struct Key: Hashable {
            let part: ReactionPart
            let isFromMe: Bool
            let handle: String?
            let type: ReactionType
        }
        var kept: [Key: MessageAnnotations.Reaction] = [:]
        var order: [Key] = []

        // Sort only matched rows. Ordering in SQL can force a scan of the date index.
        for reaction in rows.sorted(by: { ($0.date, $0.rowID) < ($1.date, $1.rowID) }) {
            let removed = ReactionType.removed(by: reaction.type)
            guard let type = removed ?? ReactionType(rawValue: reaction.type) else { continue }
            let key = Key(part: reaction.part, isFromMe: reaction.isFromMe, handle: reaction.fromHandle, type: type)
            if removed != nil {
                if kept.removeValue(forKey: key) != nil {
                    order.removeAll { $0 == key }
                }
            } else {
                if kept[key] == nil { order.append(key) }
                kept[key] = reaction
            }
        }

        return order.compactMap { kept[$0] }
    }

    static func links(in text: String) -> [String] {
        let pattern = #"https?://[^\s<>\"{}|\\^`\[\]]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }

        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }
}

struct ContextMessage: Codable {
    var matchedIn: [String]?
    var excerpt: String?
    let delivered: Bool?
    let deliveredAt: String?
    let readAt: String?
    let id: String
    let from: String
    let text: String?
    let ago: String?
    let ts: String?
    let reactions: [String]?
    let attachmentReactions: [String: [String]]?
    let replyTo: String?
    let replyToAttachment: String?
    let replyCount: Int?
    let effect: String?
    let subject: String?
    let linkTitle: String?
    let mentionsMe: Bool?
    let edited: Bool?
    let unsent: Bool?

    enum CodingKeys: String, CodingKey {
        case id, from, text, ago, ts, reactions
        case attachmentReactions = "attachment_reactions"
        case replyTo = "reply_to"
        case replyToAttachment = "reply_to_attachment"
        case effect, subject, excerpt
        case matchedIn = "matched_in"
        case linkTitle = "link_title"
        case mentionsMe = "mentions_me"
        case replyCount = "reply_count"
        case delivered
        case deliveredAt = "delivered_at"
        case readAt = "read_at"
        case edited, unsent
    }

    init(_ message: RenderedMessage, showAgo: Bool) {
        id = message.id
        from = message.from
        text = message.text
        ago = showAgo ? message.ago : nil
        ts = message.ts
        reactions = message.reactions
        attachmentReactions = message.attachmentReactions
        replyTo = message.replyTo
        replyToAttachment = message.replyToAttachment
        effect = message.effect
        subject = message.subject
        linkTitle = message.linkTitle
        mentionsMe = message.mentionsMe
        replyCount = message.replyCount
        delivered = message.receipt?.delivered
        deliveredAt = message.receipt?.deliveredAt
        readAt = message.receipt?.readAt
        edited = message.edited
        unsent = message.unsent
    }
}
