import MCP

/// Reads an argument whose schema lists its values. Any other value is an
/// error, never a silently different answer.
enum ChoiceArgument {
    static func read<Choice: CaseIterable & RawRepresentable<String>>(
        _ arguments: [String: Value]?, _ name: String
    ) throws -> Choice? {
        try read(arguments, name, choices: Choice.allCases.map(\.rawValue), parse: Choice.init(rawValue:))
    }

    static func read<Choice>(
        _ arguments: [String: Value]?, _ name: String, choices: [String], parse: (String) -> Choice?
    ) throws -> Choice? {
        guard let value = arguments?[name], !value.isNull else { return nil }
        guard let text = value.stringValue, let choice = parse(text) else {
            throw ToolFailure("validation_error", "\(name) must be one of: \(choices.joined(separator: ", "))")
        }
        return choice
    }
}

extension ContentKind {
    /// search names the kinds in the singular and get_messages in the plural.
    /// Both take either form.
    static func read(_ arguments: [String: Value]?) throws -> ContentKind? {
        try ChoiceArgument.read(arguments, "has", choices: allCases.map(\.rawValue)) { name in
            ContentKind(rawValue: name.hasSuffix("s") ? String(name.dropLast()) : name)
        }
    }
}

extension AttachmentType {
    static func readFilter(_ arguments: [String: Value]?) throws -> AttachmentType? {
        let choices = filterable.map(\.rawValue) + ["any"]
        let name = try ChoiceArgument.read(arguments, "type", choices: choices) { choices.contains($0) ? $0 : nil }
        return name.flatMap(AttachmentType.init(rawValue:))
    }
}
