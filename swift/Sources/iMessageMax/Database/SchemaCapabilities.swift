import Foundation
import SQLite3

struct SchemaCapabilities: Sendable, Equatable {
    enum Column: String, CaseIterable, Sendable {
        case messageThreadOriginatorGuid = "message.thread_originator_guid"
        case messageThreadOriginatorPart = "message.thread_originator_part"
        case messageExpressiveSendStyle = "message.expressive_send_style_id"
        case messageSubject = "message.subject"
        case messageDateEdited = "message.date_edited"
        case messageDateRetracted = "message.date_retracted"
        case messageSummaryInfo = "message.message_summary_info"
        case messageAssociatedMessageEmoji = "message.associated_message_emoji"
        case messageDateDelivered = "message.date_delivered"
        case messageService = "message.service"
        case messageDateRead = "message.date_read"
        case messageIsDelivered = "message.is_delivered"
        case messageIsAudioMessage = "message.is_audio_message"
        case messageBalloonBundleId = "message.balloon_bundle_id"
        case messagePayloadData = "message.payload_data"
        case messageDestinationCallerId = "message.destination_caller_id"
        case messageScheduleType = "message.schedule_type"
        case messageItemType = "message.item_type"
        case messageGroupActionType = "message.group_action_type"
        case messageGroupTitle = "message.group_title"
        case messageOtherHandle = "message.other_handle"
        case chatIsFiltered = "chat.is_filtered"
        case chatMessageJoinMessageDate = "chat_message_join.message_date"
        case attachmentUserInfo = "attachment.user_info"
        case attachmentHideAttachment = "attachment.hide_attachment"

        var table: String { String(rawValue.prefix { $0 != "." }) }
        var name: String { String(rawValue.drop { $0 != "." }.dropFirst()) }
    }

    private(set) var hasDateIndex = false
    private let present: Set<Column>

    static let assumed = SchemaCapabilities(present: Set(Column.allCases))

    private init(present: Set<Column>) {
        self.present = present
    }

    /// Probes an open connection. Throws `DatabaseError.queryFailed` if a
    /// PRAGMA cannot be prepared. A missing table reads as an empty set, not
    /// an error, so every flag for that table is false.
    init(probing conn: OpaquePointer) throws {
        var columnsByTable: [String: Set<String>] = [:]
        for table in Set(Column.allCases.map(\.table)) {
            columnsByTable[table] = try Self.tableColumns(conn, table: table)
        }
        var statement: OpaquePointer?
        let sql = """
            SELECT 1 FROM pragma_index_list('message') i JOIN pragma_index_info(i.name) c
            WHERE i.partial = 0 AND c.seqno = 0 AND c.name = 'date' LIMIT 1
            """
        if sqlite3_prepare_v2(conn, sql, -1, &statement, nil) == SQLITE_OK {
            defer { sqlite3_finalize(statement) }
            hasDateIndex = sqlite3_step(statement) == SQLITE_ROW
        }
        present = Set(Column.allCases.filter { columnsByTable[$0.table]?.contains($0.name) == true })
    }

    func has(_ column: Column) -> Bool { present.contains(column) }

    func without(_ columns: Column...) -> SchemaCapabilities {
        SchemaCapabilities(present: present.subtracting(columns))
    }

    var messageThreadOriginatorGuid: Bool { has(.messageThreadOriginatorGuid) }

    var features: [String: Bool] {
        Dictionary(uniqueKeysWithValues: Column.allCases.map { ($0.rawValue, has($0)) })
    }

    var threadOriginatorGuidSQL: String {
        has(.messageThreadOriginatorGuid) ? "m.thread_originator_guid" : "NULL AS thread_originator_guid"
    }
    var threadOriginatorPartSQL: String {
        has(.messageThreadOriginatorPart) ? "m.thread_originator_part" : "NULL AS thread_originator_part"
    }
    var expressiveSendStyleSQL: String {
        has(.messageExpressiveSendStyle) ? "m.expressive_send_style_id" : "NULL AS expressive_send_style_id"
    }
    var previewPredicate: String? {
        guard has(.messagePayloadData), has(.messageBalloonBundleId) else { return nil }
        return "(m.balloon_bundle_id = '\(BalloonBundle.urlPreview)' AND length(m.payload_data) BETWEEN 1 AND \(LinkPreview.maxBytes))"
    }

    var previewSQL: String {
        previewPredicate.map { "CASE WHEN \($0) THEN m.payload_data END" } ?? "NULL"
    }

    var subjectSQL: String {
        has(.messageSubject) ? "m.subject" : "NULL AS subject"
    }
    var dateEditedSQL: String {
        has(.messageDateEdited) ? "m.date_edited" : "0 AS date_edited"
    }
    var dateRetractedSQL: String {
        has(.messageDateRetracted) ? "m.date_retracted" : "0 AS date_retracted"
    }
    /// Messages clears `text` on an edited or unsent row, so only those rows
    /// need the blob.
    var summaryInfoSQL: String {
        has(.messageSummaryInfo)
            ? "CASE WHEN m.text IS NULL THEN m.message_summary_info END AS message_summary_info"
            : "NULL AS message_summary_info"
    }
    var associatedMessageEmojiSQL: String {
        has(.messageAssociatedMessageEmoji) ? "m.associated_message_emoji" : "NULL AS associated_message_emoji"
    }

    private static func tableColumns(_ conn: OpaquePointer, table: String) throws -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(conn, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(conn)))
        }
        defer { sqlite3_finalize(stmt) }
        var names = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: c).lowercased())
            }
        }
        return names
    }
}
