import Foundation

enum SenderFilter: Equatable {
    case me
    case handles([String])
    case handleContains(String)

    static func resolve(_ fromPerson: String?, resolver: ContactResolver) async -> SenderFilter? {
        guard let fromPerson, !fromPerson.isEmpty else { return nil }
        if fromPerson.lowercased() == "me" {
            return .me
        }
        let handles = await exactHandles(for: fromPerson, resolver: resolver)
        return handles.isEmpty ? .handleContains(fromPerson) : .handles(handles)
    }

    static func exactHandles(for person: String, resolver: ContactResolver) async -> [String] {
        switch PersonReference(person, region: resolver.region) {
        case .number(let handle), .email(let handle):
            return [handle]
        case .unreadableNumber(let text), .name(let text):
            return Set(await resolver.searchByName(text).map(\.handle)).sorted()
        }
    }

    /// A message I send in a 1:1 chat can carry the other person's handle, so
    /// a handle alone would count it as theirs.
    var predicate: (sql: String, params: [Any]) {
        switch self {
        case .me:
            return ("m.is_from_me = 1", [])
        case .handles(let handles):
            // Through the message's own column, so SQLite reads by the handle
            // index. A filter on the joined handle can walk every message.
            return ("m.is_from_me = 0 AND m.handle_id IN (SELECT sender.ROWID FROM handle sender WHERE \(HandleLookup.matches(handles, alias: "sender")))", handles)
        case .handleContains(let text):
            return ("m.is_from_me = 0 AND h.id LIKE ? ESCAPE '\\'", ["%\(QueryBuilder.escapeLike(text))%"])
        }
    }
}

extension QueryBuilder {
    @discardableResult
    func `where`(_ sender: SenderFilter) -> QueryBuilder {
        let predicate = sender.predicate
        return `where`(predicate.sql, params: predicate.params)
    }
}
