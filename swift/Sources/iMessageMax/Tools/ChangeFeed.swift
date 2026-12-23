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
        let delivered: Bool
        let failure: Int64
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
                Monitor the newest 256 rows in one chat for messages, edits, unsends, reactions and outbound delivery changes.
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
            throw ToolFailure("invalid_cursor", "Use the cursor returned by get_changes")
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
                let byGuid = Dictionary(rows.map { ($0.guid, $0.id) }, uniquingKeysWith: max)
                for row in rows.reversed() {
                    let prior = old[row.id]
                    if let prior, prior.guid != row.guid { gap = true; break }
                    if prior == nil && row.id <= high { continue }
                    func append(_ kind: String, _ reaction: ReactionType? = nil) {
                        changes.append(Event(kind: kind, reaction: reaction?.token(customEmoji: row.customEmoji), id: MessageIdentifier.format(row.id),
                                             target: row.target.flatMap { byGuid[$0] }.map { MessageIdentifier.format($0) }))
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
                    if row.delivered && prior?.delivered != true && row.failure == 0 { append("delivered") }
                }
            }
        }
        return [.plainText(try FormatUtils.encodeJSON(Page(cursor: next, changes: gap ? [] : changes, gap: gap)))]
    }

    private func recent(_ chat: Int64) throws -> [State] {
        let schema = try db.schema()
        let delivery = schema.has(.messageIsDelivered) ? "m.is_delivered" : "0"
        return try db.query("""
            SELECT m.ROWID, m.guid, \(schema.dateEditedSQL), \(schema.dateRetractedSQL),
                   \(schema.summaryInfoSQL), CASE WHEN m.text IS NULL THEN m.attributedBody END, m.associated_message_type,
                   \(SQLFragments.associatedTargetGuid()), m.is_from_me, \(delivery), m.error, \(schema.associatedMessageEmojiSQL)
            FROM message m WHERE m.ROWID IN (
              SELECT DISTINCT message_id FROM chat_message_join WHERE chat_id = ?
              ORDER BY message_id DESC LIMIT ?
            ) ORDER BY m.ROWID DESC
            """, params: [chat, window]) { row in
                let edited = row.int(2)
                let edit = MessageEdit(dateEdited: edited, dateRetracted: row.int(3),
                                       summaryInfo: row.blob(4),
                                       hasText: MessageTextExtractor.extract(text: nil, attributedBody: row.blob(5))?.isEmpty == false)
                let outbound = row.int(8) == 1
                return State(id: row.int(0), guid: row.string(1) ?? "", edit: edit, editedAt: edited,
                             reaction: Int(row.int(6)), customEmoji: row.string(11), target: row.string(7),
                             delivered: outbound && row.int(9) == 1, failure: outbound ? row.int(10) : 0)
            }
    }
}
