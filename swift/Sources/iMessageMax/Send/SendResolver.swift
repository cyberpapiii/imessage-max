import Foundation

enum SendDestination {
    case chatId(String)
    case recipient(String)
}

struct ResolvedSendTarget {
    let target: SendTarget
    let deliveredTo: [String]
    let chat: ChatReference?
    /// The recipient's handle for a `to:` send. Verification also looks for
    /// the message in the handle's other chats, to catch a misrouted send.
    var recipientHandle: String? = nil
    /// chat.db has no handle row for `recipientHandle`: this send starts the
    /// first conversation with it.
    var handleIsNew = false
}

enum SendResolution {
    case success(ResolvedSendTarget)
    case failure(String)
    case ambiguous([RecipientCandidate], AmbiguityReason)
}

enum AmbiguityReason: Equatable {
    /// More than one contact number or email matches the name.
    case multipleMatches
    /// The name is only part of the one matching contact's name, and Messages
    /// has never seen that contact's handle: "Sam" must not start a first
    /// conversation with a Samira the user never meant.
    case partialNameNewHandle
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

    /// Only a handle that Messages already has, or a contact saved under
    /// these digits, can be meant.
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
                // A number saved without a country
                // code is read in the Mac's region, as Messages reads it, and
                // one that cannot be read that way never reaches the cache.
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

    /// Whether `query` names every word of `name`, ignoring case, so a
    /// prefix ("Sam" for "Samira Khan") is not a full name.
    private static func isFullName(_ query: String, of name: String) -> Bool {
        ContactResolver.nameWords(query) == ContactResolver.nameWords(name)
    }

    /// A recipient goes through their existing 1:1 chat when there is one,
    /// whatever its service, so the send lands where Messages would put it
    /// and verification reads the chat that was used. A participant send
    /// always goes over iMessage: with only an SMS or RCS DM it reached a
    /// different chat, and the check of the DM reported a false mismatch.
    /// Only a handle with no DM goes through the iMessage participant.
    private func participantTarget(handle: String, displayName: String, isNew: Bool) async throws -> ResolvedSendTarget {
        guard let direct = try HandleLookup.latestDirectChat(for: handle, db: db) else {
            return ResolvedSendTarget(
                target: .participant(handle: handle, chatId: nil),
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
