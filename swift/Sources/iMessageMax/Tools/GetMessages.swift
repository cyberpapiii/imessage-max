import Foundation
import MCP

private let sessionGapHours = 4
let sessionGapNanoseconds: Int64 = Int64(sessionGapHours) * 60 * 60 * 1_000_000_000
private let maxMedia = 10

struct GetMessagesResponse: Encodable {
    let chat: ChatReference
    let people: [String: String]
    let messages: [MessageInfo]
    let sessions: [SessionInfo]
    let more: Bool
    let cursor: String?
    let mediaTruncated: Bool?
    let mediaTotal: Int?
    let mediaIncluded: Int?
    let suggestions: [String]?

    struct MessageInfo: Encodable {
        let id: String
        let ts: String?
        let text: String?
        let from: String
        let reactions: [String]?
        let media: [MediaInfo]?
        let attachments: [MessageAttachmentSummary]?
        let links: [String]?
        let sessionId: String?
        let sessionStart: Bool?
        let sessionGapHours: Double?
        let event: GroupEvent?
        let attachmentReactions: [String: [String]]?
        let replyTo: String?
        let replyToAttachment: String?
        let effect: String?
        let subject: String?
        var matchedIn: [String]?
        var excerpt: String?
        let linkTitle: String?
        let mentionsMe: Bool?
        let replyCount: Int?
        let delivered: Bool?
        let deliveredAt: String?
        let readAt: String?
        let edited: Bool?
        let unsent: Bool?

        init(
            _ message: RenderedMessage, media: [MediaInfo]?, attachments: [MessageAttachmentSummary]?,
            session: GetMessagesTool.SessionMark?
        ) {
            id = message.id
            ts = message.ts
            text = message.text
            from = message.from
            reactions = message.reactions
            self.media = media
            self.attachments = attachments
            links = message.links
            sessionId = session?.id
            sessionStart = session?.starts == true ? true : nil
            sessionGapHours = session?.gapHours
            event = message.event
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

        private enum CodingKeys: String, CodingKey {
            case id, ts, text, from, reactions, media, attachments, links
            case sessionId = "session_id"
            case sessionStart = "session_start"
            case sessionGapHours = "session_gap_hours"
            case event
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
    }

    struct MediaInfo: Encodable {
        let type: String
        let id: String
        let filename: String?
        let sizeBytes: Int?
        let sizeHuman: String?
        let dimensions: Dimensions?

        struct Dimensions: Encodable {
            let width: Int
            let height: Int
        }

        private enum CodingKeys: String, CodingKey {
            case type, id, filename, dimensions
            case sizeBytes = "size_bytes"
            case sizeHuman = "size_human"
        }
    }

    struct SessionInfo: Encodable {
        let sessionId: String
        let started: String?
        let messageCount: Int

        private enum CodingKeys: String, CodingKey {
            case sessionId = "session_id"
            case started
            case messageCount = "message_count"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case chat, people, messages, sessions, more, cursor, suggestions
        case mediaTruncated = "media_truncated"
        case mediaTotal = "media_total"
        case mediaIncluded = "media_included"
    }
}

struct GetMessagesErrorResponse: Encodable, Sendable {
    let error: String
    let message: String
    let candidates: [Candidate]?
    let suggestion: String?

    struct Candidate: Encodable, Sendable {
        let chatId: String
        let name: String
        let participantCount: Int

        private enum CodingKeys: String, CodingKey {
            case chatId = "chat_id"
            case name
            case participantCount = "participant_count"
        }
    }
}

struct GetMessagesTool: Sendable {
    static let limit = IntArgument(name: "limit", defaultValue: 50, range: 1...200)

    let db: Database
    let resolver: ContactResolver
    private let allowedRoots: [String]
    private let scanBudget: Duration

    init(
        db: Database, resolver: ContactResolver, allowedRoots: [String] = AttachmentPathPolicy.defaultRoots,
        scanBudget: Duration = ScanBudget.perCall
    ) {
        self.db = db
        self.resolver = resolver
        self.allowedRoots = allowedRoots
        self.scanBudget = scanBudget
    }

    static func definition(db: Database, resolver: ContactResolver) -> ToolDefinition {
        let tool = GetMessagesTool(db: db, resolver: resolver)

        return ToolDefinition(
            name: "get_messages",
            description: """
                Read one chat by chat_id or participants. Use names in summaries and ids for follow-up calls.
                Standard groups messages after four-hour gaps and returns attachment metadata for get_attachment.
                attachment_reactions and reply_to_attachment name the exact file when a message has several parts.
                effect invisible_ink means the sender hid the text until it is tapped, so take care before repeating it.
                Minimal skips sessions, reactions, replies and attachments unless explicitly requested.
                contains and unanswered check messages for up to \(ScanBudget.perCall.components.seconds) seconds per call, so a short page can still have more: true.
                Continue with cursor while more is true.
                """,
            inputSchema: InputSchema.object(
                properties: [
                    "chat_id": .string(description: "Chat identifier (e.g., 'chat123')"),
                    "participants": .array(
                        description: "Participant names or handles that identify the chat (alternative to chat_id)",
                        items: .string(description: "Participant name or handle")
                    ),
                    "since": .string(description: "Lower time bound: \(AppleTime.boundFormats)"),
                    "before": .string(description: "Upper time bound, in the same forms as since"),
                    "limit": .bounded(Self.limit),
                    "from_person": .string(description: "Only messages from this person (or 'me')"),
                    "contains": .string(description: "Phrase in the body, saved link title or summary, or saved voice transcript"),
                    "has": .string(
                        description: "Filter by content type",
                        enumValues: ContentKind.pluralNames
                    ),
                    "detail": .detail,
                    "include_receipts": .receipts,
                    "include_reactions": .boolean(description: "Include reaction data (default true)"),
                    "cursor": .string(description: "Pagination cursor from a previous get_messages response"),
                    "unanswered": .boolean(description: "Only return my messages that didn't receive a reply"),
                    "unanswered_hours": .integer(description: "Window in hours to check for replies (default \(IntArgument.unansweredHours.defaultValue))"),
                    "session": .string(description: "Only messages in this session of the page. session_1 holds the oldest message on the page, so keep the other arguments the same.")
                ]
            ),
            outputSchema: OutputSchema.object(
                ["chat": "object", "people": "object", "messages": "array", "sessions": "array", "more": "boolean"],
                optional: ["cursor": "string"]),
            gate: .history,
            annotations: .init(
                title: "Get Messages",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { args in
            try await tool.execute(args: args)
        }
    }

    func execute(args: [String: Value]?) async throws -> [Tool.Content] {
        let response = try await executeImpl(args: args)
        return [.plainText(try FormatUtils.encodeJSON(response))]
    }

    private func executeImpl(args: [String: Value]?) async throws -> GetMessagesResponse {
        let args = args ?? [:]

        let chatId = args["chat_id"]?.stringValue
        let participants = args["participants"]?.arrayValue?.compactMap { $0.stringValue }
        let since = try AppleTime.bound(args, "since")
        let before = try AppleTime.bound(args, "before")
        let limit = Self.limit.read(args)
        let fromPerson = args["from_person"]?.stringValue
        let contains = args["contains"]?.stringValue
        let has = try ContentKind.read(args)
        let minimal = try ResponseDetail.read(args) == .minimal
        let includeReactions = args["include_reactions"]?.boolValue ?? !minimal
        let cursor = try CursorArgument.timeline(CursorArgument.text(args, tool: "get_messages"), tool: "get_messages")
        let unanswered = args["unanswered"]?.boolValue ?? false
        let unansweredHours = IntArgument.unansweredHours.read(args)
        let sessionFilter = args["session"]?.stringValue

        let chatRef: String
        if let chatId {
            chatRef = chatId
        } else if let participants, !participants.isEmpty {
            chatRef = try await resolveParticipantsToChat(participants: participants)
        } else {
            throw ToolFailure("validation_error", "Provide either chat_id or participants")
        }
        let chat = try ChatIdentifier.resolveChat(chatRef, db: db)

        let chatParticipants = try await ChatSummaryQueries.participants(db: db, chatId: chat.id, resolver: resolver)
        var people = PeopleMap(rules: .participants)
        people.addMe()
        for (position, participant) in chatParticipants.enumerated() {
            people.add(handle: participant.handle, name: participant.name, position: position)
        }

        let filters = SearchFilters(
            words: SearchWords(phrase: contains),
            sender: await SenderFilter.resolve(fromPerson, resolver: resolver),
            has: has, since: since, before: before,
            unansweredHours: unanswered ? unansweredHours : nil
        )
        let scan = SearchScan(db: db, schema: try db.schema(), filters: filters, sort: .recentFirst, pageSize: limit)
        let page = try scan.results(
            scope: ChatScope(named: chat.id, includeFiltered: true),
            cursor: cursor,
            budget: ScanBudget(deadline: ContinuousClock.now + scanBudget)
        )
        var messageRows = page.rows.map(\.message)
        let split = minimal && sessionFilter == nil
            ? (marks: [:], sessions: []) : splitIntoSessions(messageRows)
        let sessionMarks = split.marks
        var sessions = split.sessions
        if let sessionFilter {
            messageRows.removeAll { sessionMarks[$0.id]?.id != sessionFilter }
            sessions.removeAll { $0.sessionId != sessionFilter }
        }

        var include: MessageAnnotations.Include = minimal ? [] : [.replies, .attachments]
        if args["include_receipts"]?.boolValue == true { include.insert(.receipts) }
        if includeReactions { include.insert(.reactions) }
        let annotations = try MessageAnnotations.load(
            for: messageRows,
            include: include,
            db: db
        )
        let processor = ImageProcessor()
        let renderer = MessageRenderer(
            annotations: annotations,
            labels: people.labels(noHandle: "unknown"),
            eventNames: await MessageRenderer.eventNames(for: messageRows, resolver: resolver)
        )

        var messages: [GetMessagesResponse.MessageInfo] = []
        var mediaTotal = 0
        var mediaIncluded = 0

        for row in messageRows {
            let rendered = renderer.render(row)
            var media: [GetMessagesResponse.MediaInfo] = []
            var attachments: [MessageAttachmentSummary] = []

            for att in annotations.attachments[row.id] ?? [] {
                if AttachmentType.from(mimeType: att.mimeType, uti: att.uti) == .image,
                   let path = att.filename,
                   let validatedPath = AttachmentPathPolicy.validatedPath(path, allowedRoots: allowedRoots),
                   let metadata = processor.getMetadata(at: validatedPath) {
                    mediaTotal += 1
                    if mediaIncluded < maxMedia {
                        media.append(GetMessagesResponse.MediaInfo(
                            type: "image",
                            id: AttachmentIdentifier.format(att.id),
                            filename: metadata.filename,
                            sizeBytes: metadata.sizeBytes,
                            sizeHuman: FormatUtils.fileSize(metadata.sizeBytes),
                            dimensions: .init(width: metadata.width, height: metadata.height)
                        ))
                        mediaIncluded += 1
                        continue
                    }
                }
                attachments.append(MessageAttachmentSummary(att))
            }

            var info = GetMessagesResponse.MessageInfo(
                rendered,
                media: media.isEmpty ? nil : media,
                attachments: attachments.isEmpty ? nil : attachments,
                session: sessionMarks[row.id]
            )
            if let evidence = filters.words?.evidence(for: row) {
                info.matchedIn = evidence.sources
                info.excerpt = evidence.excerpt
            }
            messages.append(info)
        }

        let identity = ChatIdentity.from(
            chatId: chat.id,
            guid: nil,
            explicitName: chat.displayName,
            rows: chatParticipants
        )

        let mediaTruncated = mediaTotal > maxMedia

        return GetMessagesResponse(
            chat: ChatReference(id: identity.mcpId, name: identity.displayName),
            people: Dictionary(uniqueKeysWithValues: people.people.map { person in
                (person.key, person.name ?? person.handle.map(PhoneUtils.formatDisplay) ?? "")
            }),
            messages: messages,
            sessions: sessions,
            more: page.cursor != nil,
            cursor: page.cursor,
            mediaTruncated: mediaTruncated ? true : nil,
            mediaTotal: mediaTruncated ? mediaTotal : nil,
            mediaIncluded: mediaTruncated ? mediaIncluded : nil,
            suggestions: messages.isEmpty
                ? [page.cursor == nil
                    ? "Try different filters or a different time range"
                    : "No match so far. Pass cursor to check older messages"]
                : nil
        )
    }
}
