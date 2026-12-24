import Foundation

struct MessageAnnotations {
    struct Reaction {
        let type: Int
        let date: Int64
        let rowID: Int64
        let part: ReactionPart
        let isFromMe: Bool
        let fromHandle: String?
        let emoji: String?
    }

    struct Attachment {
        let id: Int64
        let filename: String?
        let mimeType: String?
        let uti: String?
        let totalBytes: Int?
    }

    struct Include: OptionSet {
        let rawValue: Int
        static let reactions = Include(rawValue: 1 << 0)
        static let replies = Include(rawValue: 1 << 1)
        static let attachments = Include(rawValue: 1 << 2)
        static let receipts = Include(rawValue: 1 << 3)
    }

    var receipts: [Int64: MessageReceipt] = [:]
    var reactions: [String: [Reaction]] = [:]
    var replyToIdByGuid: [String: String] = [:]
    var replyCountByGuid: [String: Int] = [:]
    var attachments: [Int64: [Attachment]] = [:]
    /// By message guid, for the messages reacted or replied to.
    var attachmentByPart: [String: [Int: Int64]] = [:]

    static let none = MessageAnnotations()

    static func load(
        for records: [MessageRecord],
        include: Include,
        db: Database
    ) throws -> MessageAnnotations {
        var loaded = MessageAnnotations()
        guard !records.isEmpty else { return loaded }
        if include.contains(.receipts) {
            let ids = Set(records.filter { $0.isFromMe && $0.edit != .unsent }.map(\.id))
            loaded.receipts = try MessageReceipt.load(ids: ids, db: db)
        }
        let guids = uniqueGuids(records)
        if include.contains(.reactions) {
            loaded.reactions = try reactionsByGuid(db: db, messageGuids: guids)
        }
        if include.contains(.replies) {
            try loaded.loadReplies(db: db, records: records, pageGuids: guids)
        }
        var targets = Set(loaded.reactions.keys)
        if include.contains(.replies) {
            targets.formUnion(records.filter { $0.threadOriginatorPart != nil }.compactMap(\.threadOriginatorGuid))
        }
        loaded.attachmentByPart = try MessageParts.attachments(in: targets, db: db)
        if include.contains(.attachments) {
            loaded.attachments = try attachmentsByMessage(db: db, messageIds: records.map(\.id))
        }
        return loaded
    }

    func replyTo(_ record: MessageRecord) -> String? {
        record.threadOriginatorGuid.flatMap { replyToIdByGuid[$0] }
    }

    /// The file a reply is about, when the message it answers has several parts.
    func replyToAttachment(_ record: MessageRecord) -> String? {
        guard replyTo(record) != nil, let part = record.threadOriginatorPart else { return nil }
        return record.threadOriginatorGuid.flatMap { attachmentByPart[$0]?[part] }.map(AttachmentIdentifier.format)
    }

    func replyCount(_ record: MessageRecord) -> Int? {
        replyCountByGuid[record.guid]
    }

    private static func uniqueGuids(_ records: [MessageRecord]) -> [String] {
        var seen: Set<String> = []
        return records.map(\.guid).filter { seen.insert($0).inserted }
    }

    static func reactionsByGuid(db: Database, messageGuids: [String]) throws -> [String: [Reaction]] {
        guard !messageGuids.isEmpty else { return [:] }

        let schema = try db.schema()
        let target = SQLFragments.associatedTargetGuid()
        let sql = """
            SELECT \(target), m.associated_message_type, h.id,
                   \(schema.associatedMessageEmojiSQL), m.is_from_me, m.associated_message_guid, m.date, m.ROWID
            FROM message m
            LEFT JOIN handle h ON m.handle_id = h.ROWID
            WHERE m.associated_message_guid IS NOT NULL AND \(SQLFragments.tapbackOrRemoval())
              AND \(target) IN (\(SQLFragments.placeholders(messageGuids.count)))
            """

        var map: [String: [Reaction]] = [:]
        let rows = try db.query(sql, params: messageGuids) { row in
            (
                guid: row.string(0) ?? "",
                reaction: Reaction(
                    type: Int(row.int(1)),
                    date: row.int(6),
                    rowID: row.int(7),
                    part: ReactionPart(row.string(5) ?? ""),
                    isFromMe: row.int(4) == 1,
                    fromHandle: row.int(4) == 1 ? nil : row.string(2),
                    emoji: row.string(3)
                )
            )
        }
        for row in rows {
            map[row.guid, default: []].append(row.reaction)
        }
        return map
    }

    private mutating func loadReplies(db: Database, records: [MessageRecord], pageGuids: [String]) throws {
        guard try db.schema().messageThreadOriginatorGuid else { return }
        for record in records {
            replyToIdByGuid[record.guid] = MessageIdentifier.format(record.id)
        }

        let originators = Set(records.compactMap(\.threadOriginatorGuid).filter { !$0.isEmpty })
        let missing = Array(originators.subtracting(replyToIdByGuid.keys))
        if !missing.isEmpty {
            let rows = try db.query(
                "SELECT guid, ROWID FROM message WHERE guid IN (\(SQLFragments.placeholders(missing.count)))",
                params: missing
            ) { row in
                (guid: row.string(0) ?? "", id: row.int(1))
            }
            for row in rows {
                replyToIdByGuid[row.guid] = MessageIdentifier.format(row.id)
            }
        }

        let rows = try db.query(
            """
            SELECT thread_originator_guid, COUNT(*)
            FROM message m
            WHERE \(SQLFragments.conversational()) AND thread_originator_guid IN (\(SQLFragments.placeholders(pageGuids.count)))
            GROUP BY 1
            """,
            params: pageGuids
        ) { row in
            (guid: row.string(0) ?? "", count: Int(row.int(1)))
        }
        for row in rows where row.count > 0 {
            replyCountByGuid[row.guid] = row.count
        }
    }

    static func attachmentsByMessage(
        db: Database,
        messageIds: [Int64],
        ofType type: AttachmentType? = nil
    ) throws -> [Int64: [Attachment]] {
        guard !messageIds.isEmpty else { return [:] }
        let typeClause = AttachmentType.sqlPredicate(for: type, alias: "a").map { "\n  AND (\($0))" } ?? ""
        let sql = """
            SELECT maj.message_id, a.ROWID, a.filename, a.mime_type, a.uti, a.total_bytes
            FROM attachment a
            JOIN message_attachment_join maj ON a.ROWID = maj.attachment_id
            WHERE maj.message_id IN (\(SQLFragments.placeholders(messageIds.count)))
              AND \(SQLFragments.shownAttachment("a"))\(typeClause)
            ORDER BY maj.message_id, a.ROWID
            """
        var map: [Int64: [Attachment]] = [:]
        let rows = try db.query(sql, params: messageIds) { row in
            (
                messageId: row.int(0),
                attachment: Attachment(
                    id: row.int(1),
                    filename: row.string(2),
                    mimeType: row.string(3),
                    uti: row.string(4),
                    totalBytes: row.optionalInt(5).map { Int($0) }
                )
            )
        }
        for row in rows {
            map[row.messageId, default: []].append(row.attachment)
        }
        return map
    }
}
