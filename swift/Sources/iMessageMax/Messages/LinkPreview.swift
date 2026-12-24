import Foundation

struct LinkPreview {
    static let maxBytes = 65_536
    let title: String?
    let summary: String?

    var shortTitle: String? { title.map { String($0.prefix(120)) } }

    init?(_ data: Data) {
        guard let plist = BinaryPreview(data),
              let top = plist.field("$top", in: plist.root),
              let objects = plist.field("$objects", in: plist.root),
              let root = plist.object("root", in: top, objects: objects),
              let metadata = plist.object("richLinkMetadata", in: root, objects: objects),
              root != metadata else { return nil }
        func text(_ key: String) -> String? {
            guard let id = plist.object(key, in: metadata, objects: objects),
                  let value = plist.string(id)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        title = text("title")
        summary = text("summary")
        if title == nil && summary == nil { return nil }
    }
}

// Read only the fixed path above. Never instantiate archived classes or walk
// arbitrary subtrees. Even cyclic references take a fixed number of lookups.
private struct BinaryPreview {
    let root: Int
    private let bytes: [UInt8]
    private let table: Int
    private let offsets: Int
    private let refs: Int
    private let count: Int

    init?(_ data: Data) {
        guard data.count >= 40, data.count <= LinkPreview.maxBytes,
              data.starts(with: "bplist00".utf8) else { return nil }
        let b = Array(data)
        let trailer = b.count - 32
        let offsetSize = Int(b[trailer + 6]), refSize = Int(b[trailer + 7])
        guard (1...8).contains(offsetSize), (1...8).contains(refSize),
              let size = Self.number(b, trailer + 8, 8), size > 0,
              let root = Self.number(b, trailer + 16, 8), root < size,
              let table = Self.number(b, trailer + 24, 8), table >= 8,
              table + size * offsetSize == trailer else { return nil }
        self.root = root
        self.table = table
        bytes = b
        count = size
        offsets = offsetSize
        refs = refSize
    }

    // Every offset, length and index we accept fits within the input cap.
    private static func number(_ b: [UInt8], _ start: Int, _ width: Int) -> Int? {
        guard start >= 0, start + width <= b.count else { return nil }
        var n = 0
        for i in start..<(start + width) {
            n = n * 256 + Int(b[i])
            if n > LinkPreview.maxBytes { return nil }
        }
        return n
    }

    private func offset(_ id: Int) -> Int? {
        guard id < count, let p = Self.number(bytes, table + id * offsets, offsets),
              p >= 8, p < table else { return nil }
        return p
    }

    private func contents(_ id: Int, type: UInt8, width: Int) -> (start: Int, length: Int)? {
        guard let p = offset(id), bytes[p] >> 4 == type else { return nil }
        var length = Int(bytes[p] & 15)
        var start = p + 1
        if length == 15 {
            guard start < table, (0x10...0x13).contains(bytes[start]) else { return nil }
            let size = 1 << Int(bytes[start] & 15)
            guard let value = Self.number(bytes, start + 1, size) else { return nil }
            length = value
            start += 1 + size
        }
        guard start + length * width <= table else { return nil }
        return (start, length)
    }

    func string(_ id: Int, limit: Int = 16_384) -> String? {
        guard let p = offset(id) else { return nil }
        let type = bytes[p] >> 4
        let width = type == 6 ? 2 : 1
        guard type == 5 || type == 6,
              let str = contents(id, type: type, width: width), str.length <= limit else { return nil }
        return String(bytes: bytes[str.start..<(str.start + str.length * width)],
                      encoding: type == 6 ? .utf16BigEndian : .ascii)
    }

    func field(_ name: String, in id: Int) -> Int? {
        guard let dict = contents(id, type: 13, width: 2 * refs), dict.length <= 128 else { return nil }
        for i in 0..<dict.length {
            guard let key = Self.number(bytes, dict.start + i * refs, refs) else { return nil }
            if string(key, limit: 64) == name {
                return Self.number(bytes, dict.start + (dict.length + i) * refs, refs)
            }
        }
        return nil
    }

    func object(_ name: String, in dictionary: Int, objects: Int) -> Int? {
        guard let id = field(name, in: dictionary), let p = offset(id), bytes[p] >> 4 == 8,
              let array = contents(objects, type: 10, width: refs) else { return nil }
        let width = Int(bytes[p] & 15) + 1
        guard width <= 8, p + 1 + width <= table,
              let index = Self.number(bytes, p + 1, width), index > 0, index < array.length else { return nil }
        return Self.number(bytes, array.start + index * refs, refs)
    }
}
