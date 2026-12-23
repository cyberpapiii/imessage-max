import Foundation

/// How text that names one person is read. Send, find_contact and the person
/// filters all use this rule, so none of them reads a string as a different
/// person. It is strict because send acts on it: text that could hold two
/// numbers, or a number and something else, is never read as one number.
enum PersonReference: Equatable {
    /// A complete number, in E.164 form.
    case number(String)
    /// Digits or "+" text with no E.164 form: a short code, a number without
    /// its area code, or a mistyped number.
    case unreadableNumber(String)
    /// Lowercased.
    case email(String)
    case name(String)

    init(_ text: String, region: String?) {
        // Numbers copied from Contacts carry invisible direction marks.
        let trimmed = String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isBidiControl }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let main = PhoneUtils.stripExtension(trimmed)
        let suffix = trimmed.dropFirst(main.count)

        if Self.isWrittenAsNumber(main), suffix.isEmpty || Self.isExtension(suffix, of: main),
           let e164 = PhoneUtils.normalizeToE164(main, region: region) {
            self = .number(e164)
        } else if PhoneUtils.isEmail(trimmed) {
            self = .email(trimmed.lowercased())
        } else if trimmed.hasPrefix("+")
            || (Self.isWrittenAsNumber(trimmed) && (5...15).contains(Self.digitCount(trimmed))) {
            self = .unreadableNumber(trimmed)
        } else {
            self = .name(trimmed)
        }
    }

    private static func isDigit(_ character: Character) -> Bool {
        character.isNumber && character.wholeNumberValue.map { (0...9).contains($0) } == true
    }

    private static func digitCount(_ text: some StringProtocol) -> Int {
        text.count(where: isDigit)
    }

    private static func isWrittenAsNumber(_ text: String) -> Bool {
        guard text.allSatisfy({ character in
            isDigit(character) || "()+＋./-‐‑‒–—−".contains(character)
                || (character.isWhitespace && !character.isNewline)
        }) else { return false }
        // "030/1234567" splits off an area code. A later slash splits two numbers.
        guard let slash = text.firstIndex(of: "/") else { return true }
        return digitCount(text[..<slash]) <= 5 && !text[text.index(after: slash)...].contains("/")
    }

    /// "x12", "ext. 12", ",,12" or "#12" after a full-length number. Seven
    /// digits or more could be a second number.
    private static func isExtension(_ suffix: Substring, of main: String) -> Bool {
        let digits = suffix.drop { !isDigit($0) }
        return digitCount(main) >= 8
            && (1...6).contains(digits.count)
            && digits.allSatisfy(isDigit)
            && suffix.prefix(suffix.count - digits.count).allSatisfy { $0.isLetter || " .:,;#".contains($0) }
            && suffix.split(whereSeparator: { !$0.isLetter }).count <= 1
    }
}
