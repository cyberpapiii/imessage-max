import Foundation

/// One message in the short ending that list_chats returns for each chat.
struct RecentMessage: Encodable {
    let id: String
    let from: String
    let ts: String?
    let text: String
    let linkTitle: String?
    let reactions: [String]?
    let replyTo: String?
    let mentionsMe: Bool?

    enum CodingKeys: String, CodingKey {
        case id, from, ts, text, reactions
        case linkTitle = "link_title"
        case replyTo = "reply_to"
        case mentionsMe = "mentions_me"
    }
}

enum RecentMessages {
    static let maxTextLength = 400

    /// The last `count` messages of each chat, oldest first. Reactions and
    /// group events are not messages here, so they never use up the count.
    static func byChat(
        _ chatIds: [Int64],
        count: Int,
        db: Database,
        resolver: ContactResolver
    ) async throws -> [Int64: [RecentMessage]] {
        guard count > 0, !chatIds.isEmpty else { return [:] }

        let rows = try db.query(sql(chats: chatIds.count, count: count, schema: db.schema()), params: chatIds) { row in
            (chatId: row.int(MessageRecord.columnCount), message: MessageRecord(row))
        }.sorted { ($0.message.date ?? .min, $0.message.id) < ($1.message.date ?? .min, $1.message.id) }

        let messages = rows.map(\.message)
        let annotations = try MessageAnnotations.load(for: messages, include: [.reactions, .replies], db: db)
        let attachmentTypes = try MessagePreviewResolver.attachmentTypesByMessage(db: db, messageIds: messages.map(\.id))
        let renderer = MessageRenderer(
            annotations: annotations,
            labels: await SenderLabels.displayNames(
                me: "Me", unknown: "unknown", for: messages, annotations: annotations, resolver: resolver
            )
        )

        var result: [Int64: [RecentMessage]] = [:]
        for (chatId, message) in rows {
            let rendered = renderer.render(message)
            result[chatId, default: []].append(RecentMessage(
                id: rendered.id,
                from: rendered.from,
                ts: rendered.ts,
                text: text(of: message, attachmentTypes: attachmentTypes[message.id] ?? []),
                linkTitle: rendered.linkTitle,
                reactions: rendered.reactions,
                replyTo: rendered.replyTo,
                mentionsMe: rendered.mentionsMe
            ))
        }
        return result
    }

    /// CROSS JOIN keeps the chats as the outer loop. The planner could
    /// otherwise read every message and run the subquery for each one.
    static func sql(chats: Int, count: Int, schema: SchemaCapabilities) -> String {
        """
            WITH ids(chat_id) AS (
              VALUES \(Array(repeating: "(?)", count: chats).joined(separator: ","))
            )
            SELECT \(MessageRecord.selectList(schema)), i.chat_id
            FROM ids i
            CROSS JOIN message m ON m.ROWID IN (
              SELECT cmj.message_id
              FROM chat_message_join cmj
              JOIN message m2 ON m2.ROWID = cmj.message_id
              WHERE cmj.chat_id = i.chat_id AND \(SQLFragments.conversational("m2"))
              ORDER BY m2.date DESC, m2.ROWID DESC
              LIMIT \(count)
            )
            \(MessageRecord.handleJoinsSQL)
            """
    }

    private static func text(of message: MessageRecord, attachmentTypes: [AttachmentType]) -> String {
        if message.edit == .unsent { return MessagePreviewResolver.unsent }
        return MessagePreviewResolver.messageSummary(
            text: message.transcript.map { "[Audio] \($0)" } ?? message.text,
            maxLength: maxTextLength,
            attachmentTypes: attachmentTypes
        )
    }
}
