import Foundation

extension SearchTool {
    static func buildFlatResponse(
        db: Database,
        rows: [MessageInChat],
        words: SearchWords?,
        nextCursor: String?,
        includeContext: Bool,
        minimal: Bool = false,
        includeReceipts: Bool = false,
        resolver: ContactResolver,
        filteredHidden: Int?,
        countIncomplete: Bool = false,
        stop: SearchScanStop? = nil
    ) async throws -> String {
        var results: [SearchResult] = []
        let chatByID = try await ChatReferences(rows.chats, db: db, resolver: resolver)
        var windows: [MessageWindow.Anchor: MessageWindow.Context] = [:]
        if includeContext {
            let anchors = rows.map { MessageWindow.Anchor(chatId: $0.chatId, message: $0.message) }
            windows = try MessageWindow.around(anchors, before: 2, after: 2, db: db)
        }

        let records = rows.map(\.message) + windows.values.flatMap { $0.before + $0.after }
        var include: MessageAnnotations.Include = minimal ? [] : [.reactions, .replies]
        if includeReceipts { include.insert(.receipts) }
        let annotations = include.isEmpty ? .none : try MessageAnnotations.load(for: records, include: include, db: db)
        let renderer = MessageRenderer(
            annotations: annotations,
            labels: await SenderLabels.displayNames(
                me: "Me", unknown: "Unknown", for: records, annotations: annotations, resolver: resolver
            )
        )
        func contextMessages(_ records: [MessageRecord]) -> [ContextMessage]? {
            records.isEmpty ? nil : records.map { ContextMessage(renderer.render($0), showAgo: false) }
        }

        for searchRow in rows {
            let message = renderer.render(searchRow.message)

            let match = words?.match(searchRow.message)
            var result = SearchResult(
                id: message.id,
                chat: chatByID[searchRow.chatId],
                from: message.from,
                excerpt: makeExcerpt(text: match?.text ?? message.text, words: words),
                matchedIn: match?.sources,
                linkURL: SummaryPreviewFormatter.previewURL(in: searchRow.message.text, matchedIn: match?.sources),
                ago: minimal ? nil : message.ago,
                ts: message.ts,
                contextBefore: nil,
                contextAfter: nil,
                reactions: message.reactions,
                attachmentReactions: message.attachmentReactions,
                replyTo: message.replyTo,
                replyToAttachment: message.replyToAttachment,
                effect: message.effect,
                subject: message.subject,
                linkTitle: message.linkTitle,
                mentionsMe: message.mentionsMe,
                replyCount: message.replyCount,
                delivered: message.receipt?.delivered,
                deliveredAt: message.receipt?.deliveredAt,
                readAt: message.receipt?.readAt,
                edited: message.edited,
                unsent: message.unsent
            )

            if let window = windows[MessageWindow.Anchor(chatId: searchRow.chatId, message: searchRow.message)] {
                result.contextBefore = contextMessages(window.before)
                result.contextAfter = contextMessages(window.after)
            }

            results.append(result)
        }

        let response = SearchFlatResponse(
            results: results,
            total: results.count,
            more: nextCursor != nil,
            cursor: nextCursor,
            filteredHidden: filteredHidden,
            countIncomplete: countIncomplete ? true : nil,
            partial: stop.map { _ in true },
            searchedTo: stop?.searchedTo
        )
        return try FormatUtils.encodeJSON(response)
    }

    static func buildGroupedResponse(
        db: Database,
        rows: [MessageInChat],
        query: String?,
        words: SearchWords?,
        nextCursor: String?,
        resolver: ContactResolver,
        filteredHidden: Int?,
        countIncomplete: Bool = false,
        stop: SearchScanStop? = nil
    ) async throws -> String {
        let page = try await ChatPage.build(
            rows.chats,
            lastMessages: nil,
            db: db,
            resolver: resolver
        )
        let renderer = MessageRenderer(
            annotations: .none,
            labels: await SenderLabels.displayNames(me: "Me", unknown: "Unknown", for: rows.map(\.message), resolver: resolver)
        )

        let rowsByChat = Dictionary(grouping: rows, by: \.chatId)
        var chats = rowsByChat.compactMap { chatId, matches -> SearchGroupedChat? in
            guard let summary = page[chatId]?.summary else { return nil }
            let dates = matches.compactMap { AppleTime.toDate($0.message.date) }
            return SearchGroupedChat(
                id: summary.id,
                name: summary.name,
                group: summary.group,
                participantCount: summary.participantCount,
                participantsPreview: summary.participantsPreview,
                matchCount: matches.count,
                firstMatch: TimeUtils.formatISO(dates.min()),
                lastMatch: TimeUtils.formatISO(dates.max()),
                results: matches.prefix(3).map { match in
                    let message = renderer.render(match.message)
                    let evidence = words?.match(match.message)
                    return SearchSampleMessage(
                        id: message.id,
                        from: message.from,
                        excerpt: makeExcerpt(text: evidence?.text ?? message.text, words: words),
                        matchedIn: evidence?.sources,
                        linkURL: SummaryPreviewFormatter.previewURL(in: match.message.text, matchedIn: evidence?.sources),
                        ts: message.ts,
                        linkTitle: message.linkTitle,
                        mentionsMe: message.mentionsMe
                    )
                }
            )
        }
        chats.sort {
            ($0.matchCount, $0.lastMatch ?? "", $0.id) > ($1.matchCount, $1.lastMatch ?? "", $1.id)
        }

        let response = SearchGroupedResponse(
            chats: chats,
            total: chats.reduce(0) { $0 + $1.matchCount },
            chatCount: chats.count,
            query: query,
            more: nextCursor != nil,
            cursor: nextCursor,
            filteredHidden: filteredHidden,
            countIncomplete: countIncomplete ? true : nil,
            partial: stop.map { _ in true },
            searchedTo: stop?.searchedTo
        )
        return try FormatUtils.encodeJSON(response)
    }

    static func makeExcerpt(text: String?, words: SearchWords?) -> String {
        guard let text else { return "" }
        let excerptLength = 160
        let rawWindow = 4 * excerptLength
        func matchOffset(in string: String) -> Int? {
            words?.firstMatch(in: string).map { string.distance(from: string.startIndex, to: $0.lowerBound) }
        }
        let rawStart = matchOffset(in: text).map { max(0, $0 - rawWindow / 2) } ?? 0
        let source = String(text.dropFirst(rawStart).prefix(rawWindow))
        let normalized = SummaryPreviewFormatter.formattedTextPreview(
            text: source,
            maxLength: Int.max
        ) ?? source

        func withWindowPrefix(_ excerpt: String) -> String {
            if rawStart > 0 && !excerpt.hasPrefix("...") {
                return "..." + excerpt
            }
            return excerpt
        }

        guard normalized.count > excerptLength else { return withWindowPrefix(normalized) }

        let start = matchOffset(in: normalized).map { max(0, $0 - excerptLength / 2) } ?? 0
        let excerpt = normalized.dropFirst(start).prefix(excerptLength)
        let prefix = start > 0 ? "..." : ""
        let suffix = start + excerpt.count < normalized.count ? "..." : ""
        return withWindowPrefix(prefix + excerpt + suffix)
    }
}
