import Foundation

enum SendDestination {
    case chatId(String)
    case recipient(String)
    case group([String], startNew: Bool)
}

struct ResolvedSendTarget {
    let target: SendTarget
    let deliveredTo: [String]
    let chat: ChatReference?
    var recipientHandle: String? = nil
    /// chat.db has no handle row for `recipientHandle`: this send starts the
    /// first conversation with it.
    var handleIsNew = false
}

/// People no existing group holds, each with the one address to use.
struct NewGroup: Equatable {
    let handles: [String]
    let names: [String]
}

enum SendResolution {
    case success(ResolvedSendTarget)
    case newGroup(NewGroup)
    case failure(String)
    case ambiguous([RecipientCandidate], AmbiguityReason)
}

enum AmbiguityReason: Equatable {
    case multipleMatches
    /// The name is only part of the one matching contact's name, and Messages
    /// has never seen that contact's handle: "Sam" must not start a first
    /// conversation with a Samira the user never meant.
    case partialNameNewHandle
    /// More than one group fits, or one of the names could be several people.
    case severalGroups([GroupCandidate])
}

struct SendResolver: Sendable {
    private let db: Database
    private let resolver: ContactResolver

    init(db: Database, resolver: ContactResolver) {
        self.db = db
        self.resolver = resolver
    }

    func resolve(_ destination: SendDestination) async -> SendResolution {
        switch destination {
        case .chatId(let chatId): return await resolveChatId(chatId)
        case .recipient(let to): return await resolveRecipient(to)
        case .group(let people, let startNew): return await resolveGroup(people, startNew: startNew)
        }
    }

    private func resolveChatId(_ chatId: String) async -> SendResolution {
        guard let numericId = ChatIdentifier.parseRowId(chatId) else {
            return .failure("Invalid chat_id format: \(chatId)")
        }

        do {
            guard let identity = try await chatIdentity(numericId) else {
                return .failure(ClientErrorMessages.chatNotFound(chatId))
            }

            guard let guid = identity.guid, !guid.isEmpty else {
                return .failure("The chat has no guid, so the tool cannot target it exactly: \(chatId)")
            }

            guard !identity.participants.isEmpty else {
                return .failure("No participants found for chat: \(chatId)")
            }

            return .success(
                ResolvedSendTarget(
                    target: .chat(guid: guid, chatId: numericId),
                    deliveredTo: identity.participants.map(\.displayName),
                    chat: ChatReference(id: identity.mcpId, name: identity.displayName)
                )
            )
        } catch {
            return .failure(ClientErrorMessages.sanitized(error))
        }
    }

    static let maxGroupCandidates = 10

    /// The group that holds these people and nobody else. A name that fits
    /// several contacts never sends, even when only one group fits: that
    /// group may hold the wrong one of them.
    private func resolveGroup(_ people: [String], startNew: Bool) async -> SendResolution {
        var handleGroups: [[String]] = []
        var unclear: [ContactResolver.Contact] = []
        for person in people {
            let contacts = await resolver.contacts(matching: person)
            var handles = Set(contacts.flatMap(\.handles))
            switch PersonReference(person, region: resolver.region) {
            case .number(let handle), .email(let handle):
                handles.insert(handle)
            case .unreadableNumber, .name:
                if contacts.count > 1 { unclear += contacts }
            }
            guard !handles.isEmpty else {
                guard await resolver.authorization().authorized else {
                    return .failure("Cannot search by name without contacts access")
                }
                return .failure("No contact found matching '\(person)'")
            }
            handleGroups.append(handles.sorted())
        }

        do {
            let groups = try ParticipantChats(handleGroups: handleGroups, unresolved: []).chats(
                db: db, isGroup: true, noOneElse: true, order: .recent, limit: Self.maxGroupCandidates)
            if groups.count == 1, unclear.isEmpty {
                return await resolveChatId(ChatIdentifier.format(groups[0].id))
            }
            if !groups.isEmpty {
                return .ambiguous([], .severalGroups(try await groupCandidates(groups)))
            }
            if startNew { return try await resolveNewGroup(people) }
            if !unclear.isEmpty {
                let candidates = unclear.flatMap { contact in
                    contact.handles.map { RecipientCandidate(name: contact.name, handle: $0, lastContact: nil) }
                }
                return .ambiguous(Array(candidates.prefix(50)), .multipleMatches)
            }
            return .failure(
                "No group chat has exactly these people. To start one with them, pass start_new_group: true. "
                    + "find_chat with participants also lists larger groups that include them.")
        } catch {
            return .failure(ClientErrorMessages.sanitized(error))
        }
    }

    /// Everyone must be as exact as a `to:` recipient, because a group with
    /// the wrong person in it cannot be taken back.
    private func resolveNewGroup(_ people: [String]) async throws -> SendResolution {
        var handles: [String] = []
        var names: [String] = []
        var unclear: [RecipientCandidate] = []
        var reason = AmbiguityReason.multipleMatches
        for person in people {
            switch await resolveRecipient(person) {
            case .success(let target):
                guard let handle = target.recipientHandle else { return .failure("Cannot tell who '\(person)' is") }
                guard !handles.contains(handle) else { return .failure("'\(person)' is in the list twice.") }
                handles.append(handle)
                names += target.deliveredTo
            case .ambiguous(let candidates, let why):
                unclear += candidates
                reason = why
            case .failure(let message):
                return .failure(message)
            case .newGroup:
                return .failure("Cannot tell who '\(person)' is")
            }
        }
        guard unclear.isEmpty else { return .ambiguous(Array(unclear.prefix(50)), reason) }
        return .newGroup(NewGroup(handles: handles, names: names))
    }

    func reference(to chatId: Int64) async -> ChatReference? {
        guard let identity = try? await chatIdentity(chatId) else { return nil }
        return ChatReference(id: identity.mcpId, name: identity.displayName)
    }

    private func groupCandidates(_ groups: [ParticipantChats.Chat]) async throws -> [GroupCandidate] {
        let identities = try await ChatPage.identities(
            groups.map { ChatPage.Chat(id: $0.id, guid: $0.guid, explicitName: $0.displayName) },
            db: db, resolver: resolver)
        return try groups.compactMap { group in
            guard let identity = identities[group.id] else { return nil }
            let newest = try db.query(
                """
                SELECT MAX(m.date) FROM chat_message_join cmj
                JOIN message m ON m.ROWID = cmj.message_id WHERE cmj.chat_id = ?
                """, params: [group.id]
            ) { $0.optionalInt(0) }.first ?? nil
            return GroupCandidate(
                chatId: identity.mcpId,
                name: identity.displayName,
                participants: identity.participants.map(\.displayName),
                lastMessage: TimeUtils.formatCompactRelative(newest.flatMap { AppleTime.toDate($0) }) ?? "never")
        }
    }

    private func resolveRecipient(_ to: String) async -> SendResolution {
        switch PersonReference(to, region: resolver.region) {
        case .number(let number): return await resolveNumber(number, written: to)
        case .unreadableNumber(let text): return await resolveUnreadableNumber(text)
        case .email(let email): return await resolveEmail(email)
        case .name(let name): return await resolveContactName(name)
        }
    }

    /// "+" and 7 digits, the shortest E.164 numbers in use. A shorter one
    /// is a short code, which only an existing conversation can reach.
    static let shortestNewNumber = 8

    private func resolveNumber(_ number: String, written: String) async -> SendResolution {
        do {
            let raw = written.trimmingCharacters(in: .whitespacesAndNewlines)
            let known = try HandleLookup.messagesHandle(for: number, db: db)
                ?? HandleLookup.messagesHandle(for: raw, db: db)
            if known == nil, number.count < Self.shortestNewNumber {
                return .failure("No conversation found with \(written)")
            }
            return try await resolvedAddress(known ?? number, isNew: known == nil)
        } catch {
            return .failure(ClientErrorMessages.sanitized(error))
        }
    }

    private func resolveUnreadableNumber(_ text: String) async -> SendResolution {
        if text.hasPrefix("+") {
            return .failure("Invalid phone number format: \(text)")
        }
        do {
            guard let known = try HandleLookup.messagesHandle(for: text, db: db) else {
                return await resolveContactName(text)
            }
            return try await resolvedAddress(known, isNew: false)
        } catch {
            return .failure(ClientErrorMessages.sanitized(error))
        }
    }

    private func resolveEmail(_ email: String) async -> SendResolution {
        do {
            let known = try HandleLookup.messagesHandle(for: email, db: db)
            return try await resolvedAddress(known ?? email, isNew: known == nil)
        } catch {
            return .failure(ClientErrorMessages.sanitized(error))
        }
    }

    private func resolvedAddress(_ handle: String, isNew: Bool) async throws -> SendResolution {
        let name = IdentityDisplayFormatter.displayName(handle: handle, contactName: await resolver.resolve(handle))
        return .success(try await participantTarget(handle: handle, displayName: name, isNew: isNew))
    }

    private func resolveContactName(_ name: String) async -> SendResolution {
        let matches = await resolver.searchByName(name)
        if matches.isEmpty {
            let (authorized, _) = await resolver.authorization()
            guard authorized else {
                return .failure("Cannot search by name without contacts access")
            }
            return .failure("No contact found matching '\(name)'")
        }

        if matches.count == 1 {
            let match = matches[0]
            do {
                // A number saved without a country code is read in the Mac's
                // region, as Messages reads it.
                let known = try HandleLookup.messagesHandle(for: match.handle, db: db)
                if known == nil, !Self.isFullName(name, of: match.name) {
                    return .ambiguous(
                        [RecipientCandidate(name: match.name, handle: match.handle, lastContact: "never")],
                        .partialNameNewHandle
                    )
                }
                return .success(try await participantTarget(
                    handle: known ?? match.handle, displayName: match.name, isNew: known == nil))
            } catch {
                return .failure(ClientErrorMessages.sanitized(error))
            }
        }

        let capped = Array(matches.prefix(50))
        let known = (try? HandleLookup.messagesHandles(for: capped.map(\.handle), db: db)) ?? [:]
        var candidates: [(handle: String, name: String, lastContact: Date?)] = []
        for match in capped {
            candidates.append((match.handle, match.name, known[match.handle]?.lastDate.flatMap { AppleTime.toDate($0) }))
        }

        candidates.sort { lhs, rhs in
            switch (lhs.lastContact, rhs.lastContact) {
            case (nil, nil): return false
            case (nil, _): return false
            case (_, nil): return true
            case (let l?, let r?): return l > r
            }
        }

        return .ambiguous(
            candidates.map { candidate in
                RecipientCandidate(
                    name: candidate.name,
                    handle: candidate.handle,
                    lastContact: TimeUtils.formatCompactRelative(candidate.lastContact) ?? "never"
                )
            },
            .multipleMatches
        )
    }

    private static func isFullName(_ query: String, of name: String) -> Bool {
        ContactResolver.nameWords(query) == ContactResolver.nameWords(name)
    }

    /// The existing 1:1 chat, whatever its service, is where Messages would
    /// put the send. A participant send goes over iMessage whenever an
    /// iMessage account is turned on: with only an SMS or RCS DM it reached a
    /// different chat, and the check of the DM reported a false mismatch.
    private func participantTarget(handle: String, displayName: String, isNew: Bool) async throws -> ResolvedSendTarget {
        guard let direct = try HandleLookup.latestDirectChat(for: handle, db: db) else {
            return ResolvedSendTarget(
                target: .participant(handle: handle),
                deliveredTo: [displayName],
                chat: nil,
                recipientHandle: handle,
                handleIsNew: isNew
            )
        }
        var chat: ChatReference? = nil
        if let identity = try await chatIdentity(direct.chatId) {
            chat = ChatReference(id: identity.mcpId, name: identity.displayName)
        }
        return ResolvedSendTarget(
            target: .chat(guid: direct.guid, chatId: direct.chatId),
            deliveredTo: [displayName],
            chat: chat,
            recipientHandle: handle
        )
    }

    private func chatIdentity(_ chatId: Int64) async throws -> ChatIdentity? {
        let rows: [(guid: String?, displayName: String?)] = try db.query(
            "SELECT guid, display_name FROM chat WHERE ROWID = ?",
            params: [chatId]
        ) { row in
            (guid: row.string(0), displayName: row.string(1))
        }
        guard let row = rows.first else { return nil }
        let chat = ChatPage.Chat(id: chatId, guid: row.guid, explicitName: row.displayName)
        return try await ChatPage.identities([chat], db: db, resolver: resolver)[chatId]
    }
}
