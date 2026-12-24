import Foundation

/// Reads Apple's typedstream archives, the format of `attributedBody`.
///
/// Senders control these bytes, so this never uses `NSUnarchiver`, which
/// creates whatever classes the data names. It keeps only integers, strings
/// and the links between objects, checks every length, and returns nil for
/// anything malformed.
struct TypedStream {
    final class Object {
        fileprivate(set) var groups: [[Value]] = []
    }

    enum Value {
        case integer(Int)
        case bytes(Data)
        case object(Object)
        case other
    }

    private enum Shared {
        case object(Object)
        case classOrString
    }

    private struct Malformed: Error {}

    private enum Tag {
        static let int16: UInt8 = 0x81, int32: UInt8 = 0x82, float: UInt8 = 0x83
        static let new: UInt8 = 0x84, null: UInt8 = 0x85, end: UInt8 = 0x86
        static let firstReference = -110
    }

    private static let header = Data([0x04, 0x0B]) + Data("streamtyped".utf8) + Data([0x81, 0xE8, 0x03])
    private static let maximumDepth = 32
    private static let maximumValues = 200_000

    private let data: Data
    private var index: Int
    private var strings: [Data] = []
    private var shared: [Shared] = []
    private var values = 0

    /// The archive's root object.
    static func root(of data: Data) -> Object? {
        guard data.starts(with: header) else { return nil }
        var stream = TypedStream(data: Data(data), index: header.count)
        guard let group = try? stream.group(head: stream.byte(), depth: 0),
              case .object(let root)? = group.first else { return nil }
        return root
    }

    private init(data: Data, index: Int) {
        self.data = data
        self.index = index
    }

    private mutating func byte() throws -> UInt8 {
        guard index < data.count else { throw Malformed() }
        defer { index += 1 }
        return data[index]
    }

    private mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - index else { throw Malformed() }
        defer { index += count }
        return data[index..<(index + count)]
    }

    private mutating func integer(head: UInt8) throws -> Int {
        switch head {
        case Tag.int16:
            let raw = try bytes(2).reversed().reduce(UInt16(0)) { $0 << 8 | UInt16($1) }
            return Int(Int16(bitPattern: raw))
        case Tag.int32:
            let raw = try bytes(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return Int(Int32(bitPattern: raw))
        case 0x83...0x91:
            throw Malformed()
        default:
            return Int(Int8(bitPattern: head))
        }
    }

    /// A string or object seen earlier is written as its number in that table.
    private mutating func reference(head: UInt8, in count: Int) throws -> Int {
        let number = try integer(head: head) - Tag.firstReference
        guard number >= 0, number < count else { throw Malformed() }
        return number
    }

    private mutating func length() throws -> Int {
        // Lengths are unsigned, but share the signed encoding.
        let head = try byte()
        let value = try integer(head: head)
        guard value < 0 else { return value }
        return head == Tag.int16 ? value + 0x1_0000 : value
    }

    private mutating func string(head: UInt8) throws -> Data? {
        if head == Tag.null { return nil }
        guard head == Tag.new else { return strings[try reference(head: head, in: strings.count)] }
        let string = try bytes(length())
        strings.append(string)
        return string
    }

    private mutating func group(head: UInt8, depth: Int) throws -> [Value] {
        guard let encoding = try string(head: head) else { throw Malformed() }
        var types = Array(encoding)[...]
        var group: [Value] = []
        while !types.isEmpty { group.append(try value(&types, depth: depth)) }
        return group
    }

    private mutating func value(_ types: inout ArraySlice<UInt8>, depth: Int) throws -> Value {
        values += 1
        guard depth < Self.maximumDepth, values < Self.maximumValues, let type = types.popFirst() else {
            throw Malformed()
        }
        switch Character(UnicodeScalar(type)) {
        case "@":
            return try object(depth: depth)
        case "+":
            return .bytes(try bytes(length()))
        case "c", "C", "B":
            return .integer(Int(Int8(bitPattern: try byte())))
        case "s", "S", "i", "I", "l", "L", "q", "Q":
            return .integer(try integer(head: byte()))
        case "f", "d":
            let head = try byte()
            if head == Tag.float { _ = try bytes(type == UInt8(ascii: "f") ? 4 : 8) } else { _ = try integer(head: head) }
            return .other
        case "%", ":":
            _ = try string(head: byte())
            return .other
        case "*":
            let head = try byte()
            if head == Tag.new {
                _ = try string(head: byte())
                shared.append(.classOrString)
            } else if head != Tag.null {
                _ = try reference(head: head, in: shared.count)
            }
            return .other
        case "#":
            try readClass()
            return .other
        case "[":
            var count = 0
            while let digit = types.first, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(digit) {
                count = count * 10 + Int(digit - UInt8(ascii: "0"))
                guard count <= data.count else { throw Malformed() }
                types.removeFirst()
            }
            let element = types
            if element.first == UInt8(ascii: "c") || element.first == UInt8(ascii: "C") {
                types.removeFirst()
                let bytes = try bytes(count)
                guard types.popFirst() == UInt8(ascii: "]") else { throw Malformed() }
                return .bytes(bytes)
            }
            guard count > 0 else { throw Malformed() }
            for _ in 0..<count {
                types = element
                _ = try value(&types, depth: depth + 1)
            }
            guard types.popFirst() == UInt8(ascii: "]") else { throw Malformed() }
            return .other
        case "{":
            guard let equals = types.firstIndex(of: UInt8(ascii: "=")) else { throw Malformed() }
            types = types[(equals + 1)...]
            while let next = types.first, next != UInt8(ascii: "}") { _ = try value(&types, depth: depth + 1) }
            guard types.popFirst() != nil else { throw Malformed() }
            return .other
        default:
            throw Malformed()
        }
    }

    private mutating func object(depth: Int) throws -> Value {
        let head = try byte()
        if head == Tag.null { return .other }
        guard head == Tag.new else {
            guard case .object(let object) = shared[try reference(head: head, in: shared.count)] else { throw Malformed() }
            return .object(object)
        }
        let object = Object()
        shared.append(.object(object))
        try readClass()
        while true {
            let head = try byte()
            if head == Tag.end { return .object(object) }
            object.groups.append(try group(head: head, depth: depth + 1))
        }
    }

    /// A class is followed by its superclasses, up to one already written.
    private mutating func readClass() throws {
        while true {
            let head = try byte()
            if head == Tag.null { return }
            guard head == Tag.new else {
                _ = try reference(head: head, in: shared.count)
                return
            }
            _ = try string(head: byte())
            _ = try integer(head: byte())
            shared.append(.classOrString)
        }
    }
}

extension TypedStream.Object {
    /// The value of an NSString.
    var string: String? {
        guard case .bytes(let bytes)? = groups.first?.first else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    /// The value of an NSNumber, which follows its type.
    var number: Int? {
        guard case .integer(let number)? = groups.last?.first else { return nil }
        return number
    }

    /// The entries of an NSDictionary: a count, then each key and value.
    var entries: [String: TypedStream.Object] {
        guard case .integer? = groups.first?.first else { return [:] }
        let objects = groups.dropFirst().map { group -> TypedStream.Object? in
            guard case .object(let object)? = group.first else { return nil }
            return object
        }
        var entries: [String: TypedStream.Object] = [:]
        for key in stride(from: 0, to: objects.count - 1, by: 2) {
            if let name = objects[key]?.string, let value = objects[key + 1] { entries[name] = value }
        }
        return entries
    }
}
