import Foundation

enum SavedTranscript {
    private static let transcriptionKey = Data("IMAudioTranscription".utf8)

    /// Reads the `IMAudioTranscription` attribute from a typedstream
    /// attributedBody. After the key's string comes the end of that object
    /// (0x86), then the value: 0x92 0x84, a reference to the NSString class,
    /// the "+" type (a reference, or 0x84 0x01 0x2B when written in full),
    /// then the length and the UTF-8 bytes.
    static func storedTranscript(in attributedBody: Data) -> String? {
        let data = attributedBody.startIndex == 0 ? attributedBody : Data(attributedBody)
        guard let key = data.range(of: transcriptionKey) else { return nil }
        var index = key.upperBound
        func next() -> UInt8? {
            guard index < data.count else { return nil }
            defer { index += 1 }
            return data[index]
        }
        guard next() == 0x86, next() == 0x92, next() == 0x84 else { return nil }
        guard let classReference = next(), classReference >= 0x92 else { return nil }
        guard let type = next() else { return nil }
        if type == 0x84 {
            guard next() == 0x01, next() == 0x2B else { return nil }
        } else if type < 0x92 {
            return nil
        }
        guard let (length, start) = MessageTextExtractor.typedstreamLength(in: data, at: index),
              length > 0, start + length <= data.count
        else { return nil }
        let text = String(data: data[start..<(start + length)], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text : nil
    }
}
