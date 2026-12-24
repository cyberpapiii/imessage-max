import Foundation

/// The files in one message, by part number. A reaction or reply names the
/// part it is for. Files are not always stored in the order they were sent,
/// so the number alone does not say which file that is.
struct MessageParts {
    /// The attachment guid of each part that is a file.
    let files: [Int: String]
    /// How many parts the message has, text included.
    let count: Int

    init?(attributedBody: Data) {
        guard let root = TypedStream.root(of: attributedBody) else { return nil }
        var files: [Int: String] = [:]
        var parts: Set<Int> = []
        var ambiguous: Set<Int> = []
        for case .object(let object)? in root.groups.map(\.first) {
            let attributes = object.entries
            guard let part = attributes["__kIMMessagePartAttributeName"]?.number else { continue }
            parts.insert(part)
            guard let file = attributes["__kIMFileTransferGUIDAttributeName"]?.string else { continue }
            if let known = files[part], known != file { ambiguous.insert(part) }
            files[part] = file
        }
        self.files = files.filter { !ambiguous.contains($0.key) }
        count = parts.count
    }

    /// The attachment ROWID of each part that is a file, for the messages in
    /// `guids` that have more than one part. In a message with a single part
    /// there is nothing to tell apart.
    static func attachments(in guids: Set<String>, db: Database) throws -> [String: [Int: Int64]] {
        guard !guids.isEmpty else { return [:] }
        let rows = try db.query("""
            SELECT m.guid, a.ROWID, a.guid, m.attributedBody
            FROM message m
            JOIN message_attachment_join j ON j.message_id = m.ROWID
            JOIN attachment a ON a.ROWID = j.attachment_id
            WHERE m.guid IN (\(SQLFragments.placeholders(guids.count)))
              AND m.attributedBody IS NOT NULL AND \(SQLFragments.shownAttachment("a"))
            """, params: guids.sorted()) { row in
                (message: row.string(0) ?? "", id: row.int(1), file: row.string(2) ?? "", body: row.blob(3))
            }
        return Dictionary(grouping: rows, by: \.message).compactMapValues { rows in
            guard let parts = rows[0].body.flatMap(MessageParts.init(attributedBody:)), parts.count > 1 else { return nil }
            let ids = Dictionary(rows.map { ($0.file, $0.id) }, uniquingKeysWith: { first, _ in first })
            let known = parts.files.compactMapValues { ids[$0] }
            return known.isEmpty ? nil : known
        }
    }
}
