import Foundation

/// A MessagePack value, for the part of MessagePack that Fish Audio's realtime
/// speech-to-text WebSocket uses: maps with string keys, arrays, strings, binary,
/// integers, floats, booleans and nil. Extension types are refused.
/// https://github.com/msgpack/msgpack/blob/master/spec.md
enum MessagePackValue: Equatable, Sendable {
    case `nil`
    case bool(Bool)
    case int(Int64)
    /// Unsigned integers above `Int64.max`; smaller ones decode as `.int`.
    case uint(UInt64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([MessagePackValue])
    case map([String: MessagePackValue])

    subscript(key: String) -> MessagePackValue? {
        guard case .map(let map) = self else { return nil }
        return map[key]
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    var intValue: Int? {
        switch self {
        case .int(let value): Int(exactly: value)
        case .uint(let value): Int(exactly: value)
        case .double(let value): Int(exactly: value)
        default: nil
        }
    }
}

extension MessagePackValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByFloatLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral
{
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(floatLiteral value: Double) { self = .double(value) }
    init(arrayLiteral elements: MessagePackValue...) { self = .array(elements) }

    init(dictionaryLiteral elements: (String, MessagePackValue)...) {
        self = .map(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}

enum MessagePackError: Error, Equatable {
    case unexpectedEnd
    case unsupportedType(UInt8)
    case invalidString
    case trailingBytes
    case tooLarge
    case invalidMapKey
    /// Arrays and maps nest deeper than `MessagePack.maximumDepth`.
    case tooDeep
}

enum MessagePack {
    // MARK: Encoding

    /// Encodes `value`. Map keys are written in sorted order, so the same value
    /// always gives the same bytes.
    static func encode(_ value: MessagePackValue) throws -> Data {
        var data = Data()
        try write(value, into: &data)
        return data
    }

    private static func write(_ value: MessagePackValue, into data: inout Data) throws {
        switch value {
        case .nil:
            data.append(0xC0)
        case .bool(let value):
            data.append(value ? 0xC3 : 0xC2)
        case .int(let value):
            writeInteger(value, into: &data)
        case .uint(let value):
            if value <= UInt64(Int64.max) {
                writeInteger(Int64(value), into: &data)
            } else {
                data.append(0xCF)
                appendBigEndian(value, into: &data)
            }
        case .double(let value):
            data.append(0xCB)
            appendBigEndian(value.bitPattern, into: &data)
        case .string(let value):
            let bytes = Data(value.utf8)
            try writeHeader(count: bytes.count, fixPrefix: 0xA0, fixLimit: 32, sizes: (0xD9, 0xDA, 0xDB), into: &data)
            data.append(bytes)
        case .binary(let value):
            try writeHeader(count: value.count, fixPrefix: nil, fixLimit: 0, sizes: (0xC4, 0xC5, 0xC6), into: &data)
            data.append(value)
        case .array(let values):
            try writeHeader(count: values.count, fixPrefix: 0x90, fixLimit: 16, sizes: (nil, 0xDC, 0xDD), into: &data)
            for value in values {
                try write(value, into: &data)
            }
        case .map(let map):
            try writeHeader(count: map.count, fixPrefix: 0x80, fixLimit: 16, sizes: (nil, 0xDE, 0xDF), into: &data)
            for key in map.keys.sorted() {
                try write(.string(key), into: &data)
                try write(map[key]!, into: &data)
            }
        }
    }

    private static func writeInteger(_ value: Int64, into data: inout Data) {
        switch value {
        case 0...0x7F:
            data.append(UInt8(value))
        case -32..<0:
            data.append(UInt8(bitPattern: Int8(value)))
        case 0x80...0xFF:
            data.append(0xCC)
            data.append(UInt8(value))
        case 0x100...0xFFFF:
            data.append(0xCD)
            appendBigEndian(UInt16(value), into: &data)
        case 0x1_0000...0xFFFF_FFFF:
            data.append(0xCE)
            appendBigEndian(UInt32(value), into: &data)
        case 0x1_0000_0000...:
            data.append(0xCF)
            appendBigEndian(UInt64(value), into: &data)
        case -0x80 ..< -32:
            data.append(0xD0)
            data.append(UInt8(bitPattern: Int8(value)))
        case -0x8000 ..< -0x80:
            data.append(0xD1)
            appendBigEndian(UInt16(bitPattern: Int16(value)), into: &data)
        case -0x8000_0000 ..< -0x8000:
            data.append(0xD2)
            appendBigEndian(UInt32(bitPattern: Int32(value)), into: &data)
        default:
            data.append(0xD3)
            appendBigEndian(UInt64(bitPattern: value), into: &data)
        }
    }

    /// The header of a str, bin, array or map: the fix variant below `fixLimit`
    /// (if the type has one), then 8, 16 and 32-bit lengths.
    private static func writeHeader(
        count: Int,
        fixPrefix: UInt8?,
        fixLimit: Int,
        sizes: (UInt8?, UInt8, UInt8),
        into data: inout Data
    ) throws {
        if let fixPrefix, count < fixLimit {
            data.append(fixPrefix | UInt8(count))
        } else if let size8 = sizes.0, count <= 0xFF {
            data.append(size8)
            data.append(UInt8(count))
        } else if count <= 0xFFFF {
            data.append(sizes.1)
            appendBigEndian(UInt16(count), into: &data)
        } else if count <= 0xFFFF_FFFF {
            data.append(sizes.2)
            appendBigEndian(UInt32(count), into: &data)
        } else {
            throw MessagePackError.tooLarge
        }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, into data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    // MARK: Decoding

    /// How deep arrays and maps may nest. Fish Audio's messages nest two or
    /// three levels; the limit keeps a broken frame from recursing until the
    /// stack runs out.
    static let maximumDepth = 32

    /// Decodes one value that fills all of `data`. Integer map keys become
    /// strings.
    static func decode(_ data: Data) throws -> MessagePackValue {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.read()
        guard reader.offset == reader.bytes.count else { throw MessagePackError.trailingBytes }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0
        /// Arrays and maps the reader is inside of.
        private var depth = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func read() throws -> MessagePackValue {
            let type = try byte()
            switch type {
            case 0x00...0x7F:
                return .int(Int64(type))
            case 0x80...0x8F:
                return try map(count: Int(type & 0x0F))
            case 0x90...0x9F:
                return try array(count: Int(type & 0x0F))
            case 0xA0...0xBF:
                return try string(count: Int(type & 0x1F))
            case 0xE0...0xFF:
                return .int(Int64(Int8(bitPattern: type)))
            case 0xC0:
                return .nil
            case 0xC2:
                return .bool(false)
            case 0xC3:
                return .bool(true)
            case 0xC4:
                return .binary(Data(try take(Int(try unsigned(UInt8.self)))))
            case 0xC5:
                return .binary(Data(try take(Int(try unsigned(UInt16.self)))))
            case 0xC6:
                return .binary(Data(try take(Int(try unsigned(UInt32.self)))))
            case 0xCA:
                return .double(Double(Float(bitPattern: try unsigned(UInt32.self))))
            case 0xCB:
                return .double(Double(bitPattern: try unsigned(UInt64.self)))
            case 0xCC:
                return .int(Int64(try unsigned(UInt8.self)))
            case 0xCD:
                return .int(Int64(try unsigned(UInt16.self)))
            case 0xCE:
                return .int(Int64(try unsigned(UInt32.self)))
            case 0xCF:
                let value = try unsigned(UInt64.self)
                return value <= UInt64(Int64.max) ? .int(Int64(value)) : .uint(value)
            case 0xD0:
                return .int(Int64(Int8(bitPattern: try unsigned(UInt8.self))))
            case 0xD1:
                return .int(Int64(Int16(bitPattern: try unsigned(UInt16.self))))
            case 0xD2:
                return .int(Int64(Int32(bitPattern: try unsigned(UInt32.self))))
            case 0xD3:
                return .int(Int64(bitPattern: try unsigned(UInt64.self)))
            case 0xD9:
                return try string(count: Int(try unsigned(UInt8.self)))
            case 0xDA:
                return try string(count: Int(try unsigned(UInt16.self)))
            case 0xDB:
                return try string(count: Int(try unsigned(UInt32.self)))
            case 0xDC:
                return try array(count: Int(try unsigned(UInt16.self)))
            case 0xDD:
                return try array(count: Int(try unsigned(UInt32.self)))
            case 0xDE:
                return try map(count: Int(try unsigned(UInt16.self)))
            case 0xDF:
                return try map(count: Int(try unsigned(UInt32.self)))
            default:
                throw MessagePackError.unsupportedType(type)
            }
        }

        private mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw MessagePackError.unexpectedEnd }
            defer { offset += 1 }
            return bytes[offset]
        }

        private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count <= bytes.count - offset else { throw MessagePackError.unexpectedEnd }
            defer { offset += count }
            return bytes[offset ..< offset + count]
        }

        private mutating func unsigned<T: FixedWidthInteger & UnsignedInteger>(_: T.Type) throws -> T {
            try take(MemoryLayout<T>.size).reduce(T.zero) { $0 << 8 | T($1) }
        }

        private mutating func string(count: Int) throws -> MessagePackValue {
            guard let string = String(bytes: try take(count), encoding: .utf8) else {
                throw MessagePackError.invalidString
            }
            return .string(string)
        }

        private mutating func array(count: Int) throws -> MessagePackValue {
            // Each element takes at least one byte, so a count beyond the data is
            // corrupt; checking first keeps a bad header from reserving memory.
            guard count <= bytes.count - offset else { throw MessagePackError.unexpectedEnd }
            try enterContainer()
            defer { depth -= 1 }
            var values: [MessagePackValue] = []
            values.reserveCapacity(count)
            for _ in 0..<count {
                values.append(try read())
            }
            return .array(values)
        }

        private mutating func map(count: Int) throws -> MessagePackValue {
            guard count <= (bytes.count - offset) / 2 else { throw MessagePackError.unexpectedEnd }
            try enterContainer()
            defer { depth -= 1 }
            var map: [String: MessagePackValue] = [:]
            for _ in 0..<count {
                let key: String
                switch try read() {
                case .string(let value): key = value
                case .int(let value): key = String(value)
                case .uint(let value): key = String(value)
                default: throw MessagePackError.invalidMapKey
                }
                map[key] = try read()
            }
            return .map(map)
        }

        private mutating func enterContainer() throws {
            guard depth < MessagePack.maximumDepth else { throw MessagePackError.tooDeep }
            depth += 1
        }
    }
}
