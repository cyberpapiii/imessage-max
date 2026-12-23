import Foundation

extension GetMessagesTool {
    func resolveParticipantsToChat(participants: [String]) async throws -> String {
        let match = await ParticipantChats.resolve(participants, resolver: resolver)
        guard match.unresolved.isEmpty else {
            throw ToolFailure("invalid_participants", "Could not resolve any handles for participants: \(match.unresolved)")
        }

        let chats = try match.chats(db: db, order: .recent, limit: 5)
        guard chats.count != 1 else { return ChatIdentifier.format(chats[0].id) }
        guard !chats.isEmpty else {
            throw ToolFailure("chat_not_found", "No chat found with participants: \(participants)")
        }

        let participantsByChat = try await ChatSummaryQueries.participantsByChat(
            db: db,
            chatIds: chats.map(\.id),
            resolver: resolver
        )
        throw ToolFailure(code: "ambiguous_participants", body: GetMessagesErrorResponse(
            error: "ambiguous_participants",
            message: "Multiple chats found with participants: \(participants)",
            candidates: chats.map { chat in
                let identity = ChatIdentity.from(
                    chatId: chat.id,
                    guid: nil,
                    explicitName: chat.displayName,
                    rows: participantsByChat[chat.id] ?? []
                )
                return GetMessagesErrorResponse.Candidate(
                    chatId: identity.mcpId,
                    name: identity.displayName,
                    participantCount: chat.participantCount
                )
            },
            suggestion: "Specify chat_id to target the exact conversation."
        ))
    }

    struct SessionMark {
        let id: String
        var starts = false
        var gapHours: Double?
    }

    /// Splits a page, newest first, into sessions wherever a gap reaches
    /// `sessionGapNanoseconds`. Session 1 holds the oldest message on the page.
    func splitIntoSessions(_ rows: [MessageRecord]) -> (marks: [Int64: SessionMark], sessions: [GetMessagesResponse.SessionInfo]) {
        var marks: [Int64: SessionMark] = [:]
        var sessions: [(id: String, first: MessageRecord, count: Int)] = []
        var previousDate: Int64?
        for row in rows.reversed() {
            let date = row.date ?? 0
            let gap = previousDate.map { date - $0 }
            previousDate = date
            if let gap, gap < sessionGapNanoseconds {
                sessions[sessions.count - 1].count += 1
                marks[row.id] = SessionMark(id: sessions[sessions.count - 1].id)
            } else {
                let id = "session_\(sessions.count + 1)"
                sessions.append((id, row, 1))
                let hours = gap.map { Double($0) / Double(60 * 60 * 1_000_000_000) }
                marks[row.id] = SessionMark(id: id, starts: true, gapHours: hours.map { ($0 * 10).rounded() / 10 })
            }
        }
        return (marks, sessions.reversed().map { session in
            GetMessagesResponse.SessionInfo(
                sessionId: session.id,
                started: TimeUtils.formatISO(AppleTime.toDate(session.first.date)),
                messageCount: session.count
            )
        })
    }
}
