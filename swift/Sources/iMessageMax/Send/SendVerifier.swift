import Foundation
import Synchronization

enum VerificationResult: Equatable {
    case confirmed(guid: String)
    case mismatch(actualChatId: Int64)
    case failedDelivery(guid: String, errorCode: Int)
    case notFound
}

struct SendVerifier: Sendable {
    let db: Database
    let maxAttempts: Int
    let pollInterval: Duration
    private let claims = ClaimedRows()

    init(db: Database, maxAttempts: Int = 5, pollInterval: Duration = .milliseconds(200)) {
        self.db = db
        self.maxAttempts = maxAttempts
        self.pollInterval = pollInterval
    }

    func baseline() throws -> Int64 {
        try db.query("SELECT COALESCE(MAX(ROWID), 0) FROM message") { $0.int(0) }.first ?? 0
    }

    /// A row in another 1:1 chat with the handle is the same person, so it
    /// confirms: duplicate DMs (one per service, or an old thread) are
    /// common, and calling that a mismatch made agents resend.
    func verify(
        intendedChatId: Int64?,
        handle: String?,
        afterRowId: Int64,
        expectedText: String
    ) async throws -> VerificationResult {
        let normalizedExpected = expectedText
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var pendingFailure: VerificationResult? = nil

        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                await AsyncTimeout.sleep(pollInterval)
            }

            if let chatId = intendedChatId,
               let result = try scan(.chat(chatId), intendedChatId: intendedChatId,
                                     afterRowId: afterRowId,
                                     expectedText: normalizedExpected) {
                guard case .failedDelivery = result else { return result }
                pendingFailure = result
            }

            if let handle,
               let result = try scan(.handle(handle), intendedChatId: intendedChatId,
                                     afterRowId: afterRowId,
                                     expectedText: normalizedExpected) {
                guard case .failedDelivery = result else { return result }
                pendingFailure = pendingFailure ?? result
            }
        }

        return pendingFailure ?? .notFound
    }

    /// Looks for the text in the group Messages just made. `handles` are the
    /// people in it. A group reaches chat.db later than a message does.
    func verifyNewGroup(
        handles: [String], afterRowId: Int64, expectedText: String
    ) async throws -> (result: VerificationResult, chatId: Int64?) {
        let expected = expectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let people = ParticipantChats(handleGroups: handles.map { [$0] }, unresolved: [])
        var failure: (VerificationResult, Int64?)? = nil
        for attempt in 0..<(maxAttempts * 5) {
            if attempt > 0 { await AsyncTimeout.sleep(pollInterval) }
            for group in try people.chats(db: db, isGroup: true, noOneElse: true, order: .recent, limit: 10) {
                guard let result = try scan(
                    .chat(group.id), intendedChatId: group.id, afterRowId: afterRowId, expectedText: expected)
                else { continue }
                guard case .failedDelivery = result else { return (result, group.id) }
                failure = (result, group.id)
            }
        }
        // Only now: a row can recover, or a second one follow over SMS.
        if let failure { return failure }
        // Messages may have sent it to fewer people, or one by one.
        for handle in handles {
            if let row = try candidateRows(.handle(handle), afterRowId: afterRowId).first(where: {
                textMatches(row: $0, expected: expected) && !claims.isClaimed($0.rowId)
            }) {
                return (.mismatch(actualChatId: row.chatId), nil)
            }
        }
        return (.notFound, nil)
    }

    /// Whether chat.db has the text to these people, in any chat and state,
    /// leaving out rows that belong to another send.
    func hasRecord(handles: [String], afterRowId: Int64, expectedText: String) -> Bool {
        let expected = expectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let people = ParticipantChats(handleGroups: handles.map { [$0] }, unresolved: [])
        let groups = (try? people.chats(db: db, isGroup: true, noOneElse: true, order: .recent, limit: 10)) ?? []
        return (groups.map { .chat($0.id) } + handles.map(Scope.handle)).contains { scope in
            let rows = (try? candidateRows(scope, afterRowId: afterRowId)) ?? []
            return rows.contains { textMatches(row: $0, expected: expected) && !claims.isClaimed($0.rowId) }
        }
    }

    private enum Scope {
        case chat(Int64)
        case handle(String)
    }

    private struct MessageRow {
        let rowId: Int64
        let guid: String
        let text: String?
        let attributedBody: Data?
        let error: Int64
        let chatId: Int64
        /// The row is in a 1:1 chat. Read only for the handle scope.
        let inDirectChat: Bool
    }

    private func candidateRows(_ scope: Scope, afterRowId: Int64) throws -> [MessageRow] {
        let joins: String
        let filter: String
        let scopeParam: Any
        let direct: String
        switch scope {
        case .chat(let chatId):
            joins = ""
            filter = "cmj.chat_id = ?"
            scopeParam = chatId
            direct = "0"
        case .handle(let handle):
            joins = """
                JOIN chat c ON cmj.chat_id = c.ROWID
                JOIN chat_handle_join chj ON c.ROWID = chj.chat_id
                JOIN handle h ON chj.handle_id = h.ROWID
                """
            filter = HandleLookup.matches([handle])
            scopeParam = handle
            direct = HandleLookup.isDirectChat()
        }
        return try db.query(
            """
            SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.error, cmj.chat_id, \(direct)
            FROM message m
            JOIN chat_message_join cmj ON m.ROWID = cmj.message_id
            \(joins)
            WHERE \(filter)
              AND m.is_from_me = 1
              AND \(SQLFragments.notReaction())
              AND m.ROWID > ?
            ORDER BY m.ROWID ASC
            LIMIT 200
            """,
            params: [scopeParam, afterRowId]
        ) { row in
            MessageRow(
                rowId: row.int(0),
                guid: row.string(1) ?? "",
                text: row.string(2),
                attributedBody: row.blob(3),
                error: row.int(4),
                chatId: row.int(5),
                inDirectChat: row.int(6) != 0
            )
        }
    }

    private func scan(
        _ scope: Scope,
        intendedChatId: Int64?,
        afterRowId: Int64,
        expectedText: String
    ) throws -> VerificationResult? {
        var failedMatch: MessageRow? = nil
        for row in try candidateRows(scope, afterRowId: afterRowId) {
            guard textMatches(row: row, expected: expectedText), !claims.isClaimed(row.rowId) else { continue }
            if row.chatId != intendedChatId, !row.inDirectChat {
                if row.error == 0 {
                    return .mismatch(actualChatId: row.chatId)
                }
                continue
            }
            if row.error == 0 {
                guard claims.claim(row.rowId) else { continue }
                return .confirmed(guid: row.guid)
            }
            if failedMatch == nil { failedMatch = row }
        }
        if let failed = failedMatch {
            return .failedDelivery(guid: failed.guid, errorCode: Int(failed.error))
        }
        return nil
    }

    private func textMatches(row: MessageRow, expected: String) -> Bool {
        guard let extracted = MessageTextExtractor.extract(
            text: row.text,
            attributedBody: row.attributedBody
        ) else { return false }

        let normalized = extracted.trimmingCharacters(in: .whitespacesAndNewlines)

        if normalized == expected { return true }

        return normalized.compare(
            expected,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) == .orderedSame
    }
}

private final class ClaimedRows: Sendable {
    private let rows = Mutex<Set<Int64>>([])

    func isClaimed(_ rowId: Int64) -> Bool {
        rows.withLock { $0.contains(rowId) }
    }

    func claim(_ rowId: Int64) -> Bool {
        rows.withLock { $0.insert(rowId).inserted }
    }
}
