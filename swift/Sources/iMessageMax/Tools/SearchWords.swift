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

    /// Matches `phrase` as one piece, spaces included.
    init?(phrase: String?) {
        guard let phrase, !phrase.isEmpty else { return nil }
        self.phrase = phrase
        terms = [phrase]
        matchAll = true
        fuzzy = false
    }

    private static let termLimit = 8

    // Dropping an OR term or requiring an exact fuzzy match would lose candidates.
    var scansAllText: Bool { !hasTerms || fuzzy || (!matchAll && terms.count > Self.termLimit) }

    func prefilter(_ builder: QueryBuilder) {
        if scansAllText {
            builder.where("(m.text IS NOT NULL OR m.attributedBody IS NOT NULL)")
            return
        }
        let matches = terms.prefix(Self.termLimit).map { SQLFragments.textMayContain($0) }
        let joiner = matchAll ? " AND " : " OR "
        builder.where("(\(matches.map(\.sql).joined(separator: joiner)))", params: matches.flatMap(\.bindings))
    }

    func matches(_ text: String?) -> Bool {
        guard let text else { return false }
        let words = fuzzyWords(in: text)
        func found(_ term: String) -> Bool { locate(term, in: text, words: words) != nil }
        return matchAll ? terms.allSatisfy(found) : terms.contains(where: found)
    }

    /// The part of `text` to show for a match: the whole query where it stands
    /// as typed, otherwise the earliest word that matches.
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
    // Keep two narrow bands even for very long words.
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
