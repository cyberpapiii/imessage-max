import Foundation
import MCP

/// Cursors name immutable snapshots. Reading the same cursor twice never
/// consumes a change for another reader. No message body is kept or returned.
actor ChangeFeed {
    private struct State {
        let id: Int64
        let guid: String
        let edit: MessageEdit
        let editedAt: Int64
        let reaction: Int
        let customEmoji: String?
        let target: String?
        let part: ReactionPart?
        let author: String?
        let event: GroupEvent?
        var receipt: MessageReceipt?
        let delivered: Bool
        let failure: Int64
        var hasDelivery: Bool { delivered || receipt?.delivered == true }
    }

    private struct Snapshot {
        let chat: Int64
        let file: DatabaseFileIdentity?
        let rows: [State]
        let created = ContinuousClock.now
    }

    private struct Event: Encodable {
        let kind: String
        let reaction: String?
        let id: String
        let target: String?
        let from: String?
        let targetPart: Int?
        let targetAttachment: String?
        let balloon: Bool?
        let event: GroupEvent?
        let deliveredAt: String?
        let readAt: String?

        enum CodingKeys: String, CodingKey {
            case kind, reaction, id, target, from, balloon, event
            case targetPart = "target_part"
            case targetAttachment = "target_attachment"
            case deliveredAt = "delivered_at"
            case readAt = "read_at"
        }
    }

    private struct Page: Encodable {
        let cursor: String
        let changes: [Event]
        let gap: Bool
    }

    private var snapshots: [String: Snapshot] = [:]
    private let db: Database
    private let window: Int

    init(db: Database, window: Int = 256) {
        self.db = db
        self.window = window
    }

    static func definition(db: Database) -> ToolDefinition {
        let feed = ChangeFeed(db: db)
        return ToolDefinition(
            name: "get_changes",
            description: """
                Monitor the newest 256 rows in one chat for messages, edits, unsends, reactions, group events and outbound delivery changes.
                Reactions include from (me or handle) and target_part, target_attachment or balloon when known. Group messages can carry event.
                Read receipts are for outgoing direct iMessages only. Missing receipts mean unknown, not unread.
                Omit cursor to start now. Poll with the returned cursor. On gap, refresh history. Older changes can be missed.
                Use get_messages_since for complete new-message pagination. No message bodies.
                """,
            inputSchema: InputSchema.object(properties: [
                "chat_id": .string(description: "Exact chat id"),
                "cursor": .string(description: "Previous get_changes cursor for this chat")
            ], required: ["chat_id"]),
            outputSchema: OutputSchema.object(["cursor": "string", "changes": "array", "gap": "boolean"]),
            gate: .history,
            annotations: .init(title: "Get Changes", readOnlyHint: true, destructiveHint: false,
                               idempotentHint: true, openWorldHint: false)
        ) { args in
            try await feed.read(args)
        }
    }

    func read(_ args: [String: Value]?) throws -> [Tool.Content] {
        guard let raw = args?["chat_id"]?.stringValue, ChatIdentifier.parseRowId(raw) != nil else {
            throw ToolFailure("invalid_chat", "Provide an exact chat_id")
        }
        let chat = try ChatIdentifier.resolve(raw, db: db)
        let cursor = args?["cursor"]?.stringValue
        if args?["cursor"] != nil && cursor.flatMap(UUID.init(uuidString:)) == nil {
            throw ToolFailure.invalidCursor(tool: "get_changes")
        }
        snapshots = snapshots.filter { ContinuousClock.now - $0.value.created < .seconds(900) }
        let previous = cursor.flatMap { snapshots[$0] }
        if let previous, previous.chat != chat {
            throw ToolFailure("invalid_cursor", "This cursor belongs to a different chat")
        }
        let file = db.fileIdentity
        let rows = try recent(chat)
        try Task.checkCancellation()
        let next = UUID().uuidString
        if snapshots.count >= 64, let oldest = snapshots.min(by: { $0.value.created < $1.value.created }) {
            snapshots.removeValue(forKey: oldest.key)
        }
        snapshots[next] = Snapshot(chat: chat, file: file, rows: rows)
        var gap = cursor != nil && previous == nil
        var changes: [Event] = []
        if let previous {
            let old = Dictionary(uniqueKeysWithValues: previous.rows.map { ($0.id, $0) })
            let ids = Set(rows.map(\.id))
            let high = previous.rows.first?.id ?? 0
            gap = file != previous.file || (high > 0 && !ids.contains(high)) ||
                (high == 0 && rows.count == window)
            if !gap {
                let targets = Set(rows.filter { $0.id > high && $0.reaction != 0 }.compactMap(\.target))
                let byGuid = try targetIDs(targets, in: chat)
                let files = try MessageParts.attachments(in: Set(byGuid.keys), db: db)
                for row in rows.reversed() {
                    let prior = old[row.id]
                    if let prior, prior.guid != row.guid { gap = true; break }
                    if prior == nil && row.id <= high { continue }
                    func append(_ kind: String, _ reaction: ReactionType? = nil) {
                        changes.append(Event(
                            kind: kind, reaction: reaction?.token(customEmoji: row.customEmoji),
                            id: MessageIdentifier.format(row.id),
                            target: row.target.flatMap { byGuid[$0] }.map(MessageIdentifier.format),
                            from: row.author, targetPart: row.part?.index,
                            targetAttachment: row.target.flatMap { files[$0] }.flatMap { files in row.part?.index.flatMap { files[$0] } }
                                .map(AttachmentIdentifier.format),
                            balloon: row.part == .balloon ? true : nil,
                            event: kind == "message" ? row.event : nil,
                            deliveredAt: kind == "delivered" ? row.receipt?.deliveredAt : nil,
                            readAt: kind == "read" ? row.receipt?.readAt : nil
                        ))
                    }
                    if row.reaction != 0 {
                        if prior == nil {
                            if let type = ReactionType(rawValue: row.reaction) { append("reaction_added", type) }
                            if let type = ReactionType.removed(by: row.reaction) { append("reaction_removed", type) }
                        }
                        continue
                    }
                    if prior == nil { append("message") }
                    if row.edit == .unsent && prior?.edit != .unsent { append("unsent") }
                    if row.edit == .edited && row.editedAt != prior?.editedAt { append("edited") }
                    if row.failure != 0 && row.failure != prior?.failure { append("failed_delivery") }
                    if row.failure == 0 && row.edit != .unsent {
                        if row.hasDelivery && prior?.hasDelivery != true { append("delivered") }
                        if row.receipt?.readAt != nil && prior?.receipt?.readAt == nil { append("read") }
                    }
                }
            }
        }
        return [.plainText(try FormatUtils.encodeJSON(Page(cursor: next, changes: gap ? [] : changes, gap: gap)))]
    }

    // A new reaction may refer to a message older than the snapshot.
    private func targetIDs(_ targets: Set<String>, in chat: Int64) throws -> [String: Int64] {
        guard !targets.isEmpty else { return [:] }
        let rows = try db.query("""
            SELECT m.guid, m.ROWID FROM message m
            WHERE m.guid IN (\(SQLFragments.placeholders(targets.count)))
              AND EXISTS (SELECT 1 FROM chat_message_join j WHERE j.message_id = m.ROWID AND j.chat_id = ?)
            """, params: targets.map { $0 as Any } + [chat]) { ($0.string(0) ?? "", $0.int(1)) }
        return Dictionary(rows, uniquingKeysWith: max)
    }

    private func recent(_ chat: Int64) throws -> [State] {
        let schema = try db.schema()
        let delivery = schema.has(.messageIsDelivered) ? "m.is_delivered" : "0"
        let item = schema.has(.messageItemType) ? "m.item_type" : "0"
        let action = schema.has(.messageGroupActionType) ? "m.group_action_type" : "NULL"
        let title = schema.has(.messageGroupTitle) ? "m.group_title" : "NULL"
        let other = schema.has(.messageOtherHandle) ? "m.other_handle" : "NULL"
        var rows = try db.query("""
            SELECT m.ROWID, m.guid, \(schema.dateEditedSQL), \(schema.dateRetractedSQL),
                   \(schema.summaryInfoSQL), CASE WHEN m.text IS NULL THEN m.attributedBody END, m.associated_message_type,
                   \(SQLFragments.associatedTargetGuid()), m.is_from_me, \(delivery), m.error, \(schema.associatedMessageEmojiSQL),
                   m.associated_message_guid, h.id, \(item), \(action), \(title), oh.id
            FROM message m LEFT JOIN \(MessageRecord.senderJoin)
            LEFT JOIN handle oh ON oh.ROWID = \(other)
            WHERE m.ROWID IN (
              SELECT DISTINCT message_id FROM chat_message_join WHERE chat_id = ?
              ORDER BY message_id DESC LIMIT ?
            ) ORDER BY m.ROWID DESC
            """, params: [chat, window]) { row in
                let edited = row.int(2)
                let edit = MessageEdit(dateEdited: edited, dateRetracted: row.int(3),
                                       summaryInfo: row.blob(4),
                                       hasText: MessageTextExtractor.extract(text: nil, attributedBody: row.blob(5))?.isEmpty == false)
                let outbound = row.int(8) == 1
                let reaction = Int(row.int(6))
                let event = GroupEvent.classify(itemType: Int(row.int(14)), groupActionType: Int(row.optionalInt(15) ?? -1),
                                                groupTitle: row.string(16), otherHandleName: row.string(17))
                let reference = reaction == 0 ? nil : row.string(12)
                return State(id: row.int(0), guid: row.string(1) ?? "", edit: edit, editedAt: edited,
                             reaction: reaction, customEmoji: row.string(11), target: reaction == 0 ? nil : row.string(7),
                             part: reference.map(ReactionPart.init),
                             author: reaction != 0 || event != nil ? (outbound ? "me" : row.string(13)) : nil,
                             event: event, delivered: outbound && row.int(9) == 1, failure: outbound ? row.int(10) : 0)
            }
        let ids = Set(rows.filter { $0.reaction == 0 && $0.edit != .unsent }.map(\.id))
        let receipts = try MessageReceipt.load(ids: ids, db: db)
        for index in rows.indices { rows[index].receipt = receipts[rows[index].id] }
        return rows
    }
}
