import Foundation

struct SearchWords {
    private let phrase: String
    private let terms: [String]
    private let matchAll: Bool
    private let fuzzy: Bool

    var hasTerms: Bool { !terms.isEmpty }

    init?(_ query: String?, matchAll: Bool, fuzzy: Bool) {
        guard let raw = query, !raw.isEmpty else { return nil }
        let query = raw.trimmingCharacters(in: .whitespaces).lowercased()
        let words = query.split(separator: " ").filter { $0.count >= 2 }.map(String.init)
        phrase = query
        terms = words.isEmpty && !query.isEmpty ? [query] : words
        self.matchAll = matchAll
        self.fuzzy = fuzzy
    }

    init?(phrase: String?) {
        guard let phrase, !phrase.isEmpty else { return nil }
        self.phrase = phrase
        terms = [phrase]
        matchAll = true
        fuzzy = false
    }

    private static let termLimit = 8

    var scansAllText: Bool { !hasTerms || fuzzy || (!matchAll && terms.count > Self.termLimit) }

    func prefilter(_ builder: QueryBuilder, schema: SchemaCapabilities) {
        if scansAllText {
            let preview = schema.previewPredicate.map { " OR \($0)" } ?? ""
            builder.where("(m.text IS NOT NULL OR m.attributedBody IS NOT NULL\(preview))")
            return
        }
        let matches = terms.prefix(Self.termLimit).map { term -> (sql: String, bindings: [Any]) in
            var candidate = SQLFragments.textMayContain(term)
            var sources = [candidate.sql]
            let ascii = term.utf8.allSatisfy { $0 < 128 }
            if let preview = schema.previewPredicate {
                if ascii {
                    // A binary plist stores the whole string as ASCII or UTF-16BE.
                    // Bind blobs so embedded zeroes survive SQLite's text API.
                    let bytes = "CAST(lower(m.payload_data) AS BLOB)"
                    sources.append("(\(preview) AND (instr(\(bytes), ?) > 0 OR instr(\(bytes), ?) > 0))")
                    let lower = term.lowercased()
                    candidate.bindings.append(Data(lower.utf8))
                    candidate.bindings.append(Data(lower.utf8.flatMap { [UInt8(0), $0] }))
                } else {
                    sources.append(preview)
                }
            }
            if !ascii && schema.has(.messageIsAudioMessage) { sources.append("m.is_audio_message = 1") }
            return ("(" + sources.joined(separator: " OR ") + ")", candidate.bindings)
        }
        let joiner = matchAll ? " AND " : " OR "
        builder.where("(\(matches.map(\.sql).joined(separator: joiner)))", params: matches.flatMap(\.bindings))
    }

    struct Match {
        let sources: [String]?
        let text: String?
    }

    /// Prefer the body. A required word can be satisfied by a different
    /// field from its neighbors, but a phrase never spans fields.
    func match(_ message: MessageRecord) -> Match? {
        var remaining = terms
        var sources: [String] = []
        var excerpt: String?
        for (name, value) in [("body", message.text), ("link_title", message.preview?.title),
                              ("link_summary", message.preview?.summary), ("transcript", message.transcript)] {
            guard let value else { continue }
            let words = fuzzyWords(in: value)
            if matchAll {
                let previous = remaining.count
                remaining.removeAll { locate($0, in: value, words: words) != nil }
                guard previous != remaining.count else { continue }
            } else {
                guard terms.contains(where: { locate($0, in: value, words: words) != nil }) else { continue }
            }
            if name != "body" {
                sources.append(name)
                if excerpt == nil { excerpt = value }
            }
            if !matchAll || remaining.isEmpty {
                return Match(sources: sources.isEmpty ? nil : sources, text: excerpt ?? message.text)
            }
        }
        return nil
    }

    /// The contains tools already return the body. Explain only hits the body cannot explain.
    func evidence(for message: MessageRecord) -> (sources: [String], excerpt: String)? {
        guard let match = match(message), let sources = match.sources else { return nil }
        return (sources, SearchTool.makeExcerpt(text: match.text, words: self))
    }

    func firstMatch(in text: String) -> Range<String.Index>? {
        if let whole = locate(phrase, in: text, words: []) { return whole }
        let words = fuzzyWords(in: text)
        return terms.compactMap { locate($0, in: text, words: words) }.min { $0.lowerBound < $1.lowerBound }
    }

    private func fuzzyWords(in text: String) -> [(text: String, range: Range<String.Index>)] {
        guard fuzzy else { return [] }
        return text.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { ($0.lowercased(), $0.startIndex..<$0.endIndex) }
    }

    private func locate(
        _ term: String, in text: String, words: [(text: String, range: Range<String.Index>)]
    ) -> Range<String.Index>? {
        if let exact = text.range(of: term, options: .caseInsensitive) { return exact }
        let distance = term.count <= 4 ? 1 : 2
        return words.first {
            abs($0.text.count - term.count) <= distance && Self.within(distance, term, $0.text)
        }?.range
    }

    // Only cells within the edit budget of the diagonal can contribute.
    static func within(_ limit: Int, _ term: String, _ word: String) -> Bool {
        let target = Array(word)
        let m = term.count, n = target.count
        guard abs(m - n) <= limit else { return false }
        if m == 0 || n == 0 { return max(m, n) <= limit }
        let infinity = limit + 1
        let width = 2 * limit + 3
        var previous = [Int](repeating: infinity, count: width)
        var current = previous
        for j in 0...min(limit, n) { previous[j + limit + 1] = j }
        for (index, character) in term.enumerated() {
            let i = index + 1
            let start = max(0, i - limit), end = min(n, i + limit)
            var best = infinity
            for j in start...end {
                let k = j - i + limit + 1
                if j == 0 {
                    current[k] = i
                } else {
                    let cost = character == target[j - 1] ? 0 : 1
                    current[k] = min(previous[k] + cost, previous[k + 1] + 1, current[k - 1] + 1)
                }
                best = min(best, current[k])
            }
            if best > limit { return false }
            swap(&previous, &current)
        }
        return previous[n - m + limit + 1] <= limit
    }
}
