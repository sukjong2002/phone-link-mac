import Foundation

public indirect enum MessagePack: Sendable, Equatable {
    case null, bool(Bool), int(Int64), string(String), bytes(Data), array([Self]), map([String: Self])

    case float32(UInt32), float64(UInt64), extensionValue(Int8, Data)

    public var string: String? { if case let .string(value) = self { value } else { nil } }
    public var int: Int? {
        switch self {
        case let .int(value): Int(exactly: value)
        case let .float32(bits): Int(exactly: Float(bitPattern: bits))
        case let .float64(bits): Int(exactly: Double(bitPattern: bits))
        default: nil
        }
    }
    public var array: [Self]? { if case let .array(value) = self { value } else { nil } }
    public subscript(_ key: String) -> Self? { if case let .map(value) = self { value[key] } else { nil } }

    public func encode() -> Data {
        func prefix(_ size: Int, fix: UInt8?, max: Int, short: UInt8?, medium: UInt8, long: UInt8) -> Data {
            if let fix, size <= max { return Data([fix | UInt8(size)]) }
            if let short, size <= 255 { return Data([short, UInt8(size)]) }
            if size <= 65535 { return Data([medium]) + fixedBytes(UInt16(size), littleEndian: false) }
            return Data([long]) + fixedBytes(UInt32(size), littleEndian: false)
        }
        switch self {
        case .null: return Data([0xc0])
        case let .bool(value): return Data([value ? 0xc3 : 0xc2])
        case let .int(value):
            if (-32...127).contains(value) { return Data([UInt8(truncatingIfNeeded: value)]) }
            if let small = UInt8(exactly: value) { return Data([0xcc, small]) }
            if let small = UInt16(exactly: value) { return Data([0xcd]) + fixedBytes(small, littleEndian: false) }
            if let small = UInt32(exactly: value) { return Data([0xce]) + fixedBytes(small, littleEndian: false) }
            if let small = Int8(exactly: value) { return Data([0xd0, UInt8(bitPattern: small)]) }
            if let small = Int16(exactly: value) { return Data([0xd1]) + fixedBytes(small, littleEndian: false) }
            if let small = Int32(exactly: value) { return Data([0xd2]) + fixedBytes(small, littleEndian: false) }
            return Data([0xd3]) + fixedBytes(value, littleEndian: false)
        case let .float32(bits): return Data([0xca]) + fixedBytes(bits, littleEndian: false)
        case let .float64(bits): return Data([0xcb]) + fixedBytes(bits, littleEndian: false)
        case let .extensionValue(type, value):
            let fixedTags: [Int: UInt8] = [1: 0xd4, 2: 0xd5, 4: 0xd6, 8: 0xd7, 16: 0xd8]
            let length = fixedTags[value.count].map { Data([$0]) }
                ?? prefix(value.count, fix: nil, max: 0, short: 0xc7, medium: 0xc8, long: 0xc9)
            return length + Data([UInt8(bitPattern: type)]) + value
        case let .string(value):
            let data = Data(value.utf8)
            return prefix(data.count, fix: 0xa0, max: 31, short: 0xd9, medium: 0xda, long: 0xdb) + data
        case let .bytes(value):
            return prefix(value.count, fix: nil, max: 0, short: 0xc4, medium: 0xc5, long: 0xc6) + value
        case let .array(values):
            return values.reduce(into: prefix(values.count, fix: 0x90, max: 15, short: nil, medium: 0xdc, long: 0xdd)) {
                $0 += $1.encode()
            }
        case let .map(values):
            return values.keys.sorted().reduce(into: prefix(values.count, fix: 0x80, max: 15, short: nil, medium: 0xde, long: 0xdf)) {
                $0 += Self.string($1).encode()
                $0 += values[$1]!.encode()
            }
        }
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= wireLimit else { throw WireError.limitExceeded }
        var reader = ByteReader(data)
        let value = try read(&reader, depth: 0)
        guard reader.remaining == 0 else { throw WireError.malformed }
        return value
    }

    private static func read(_ reader: inout ByteReader, depth: Int) throws -> Self {
        guard depth < 32 else { throw WireError.limitExceeded }
        let tag = try reader.byte()
        func array(_ reader: inout ByteReader, _ count: Int) throws -> Self {
            guard count <= reader.remaining else { throw WireError.truncated }
            return .array(try (0..<count).map { _ in try read(&reader, depth: depth + 1) })
        }
        func map(_ reader: inout ByteReader, _ count: Int) throws -> Self {
            guard count <= reader.remaining / 2 else { throw WireError.truncated }
            var values: [String: Self] = [:]
            for _ in 0..<count {
                guard let key = try read(&reader, depth: depth + 1).string, values[key] == nil else { throw WireError.malformed }
                values[key] = try read(&reader, depth: depth + 1)
            }
            return .map(values)
        }
        func length(_ reader: inout ByteReader, small: UInt8, medium: UInt8) throws -> Int {
            if tag == small { return Int(try reader.byte()) }
            if tag == medium { return Int(try reader.fixed(UInt16.self, littleEndian: false)) }
            return Int(try reader.fixed(UInt32.self, littleEndian: false))
        }
        switch tag {
        case 0...0x7f: return .int(Int64(tag))
        case 0x80...0x8f: return try map(&reader, Int(tag & 15))
        case 0x90...0x9f: return try array(&reader, Int(tag & 15))
        case 0xa0...0xbf: return .string(try reader.text(Int(tag & 31)))
        case 0xc0: return .null
        case 0xc2, 0xc3: return .bool(tag == 0xc3)
        case 0xc4...0xc6:
            let size = try length(&reader, small: 0xc4, medium: 0xc5)
            return .bytes(try reader.take(size))
        case 0xc7...0xc9:
            let size = try length(&reader, small: 0xc7, medium: 0xc8)
            let type = Int8(bitPattern: try reader.byte())
            return .extensionValue(type, try reader.take(size))
        case 0xca: return .float32(try reader.fixed(UInt32.self, littleEndian: false))
        case 0xcb: return .float64(try reader.fixed(UInt64.self, littleEndian: false))
        case 0xcc: return .int(Int64(try reader.byte()))
        case 0xcd: return .int(Int64(try reader.fixed(UInt16.self, littleEndian: false)))
        case 0xce: return .int(Int64(try reader.fixed(UInt32.self, littleEndian: false)))
        case 0xcf:
            guard let number = Int64(exactly: try reader.fixed(UInt64.self, littleEndian: false)) else { throw WireError.unsupported }
            return .int(number)
        case 0xd0: return .int(Int64(Int8(bitPattern: try reader.byte())))
        case 0xd1: return .int(Int64(try reader.fixed(Int16.self, littleEndian: false)))
        case 0xd2: return .int(Int64(try reader.fixed(Int32.self, littleEndian: false)))
        case 0xd3: return .int(try reader.fixed(Int64.self, littleEndian: false))
        case 0xd4...0xd8:
            let type = Int8(bitPattern: try reader.byte())
            return .extensionValue(type, try reader.take(1 << Int(tag - 0xd4)))
        case 0xd9...0xdb:
            let size = try length(&reader, small: 0xd9, medium: 0xda)
            return .string(try reader.text(size))
        case 0xdc, 0xdd:
            let size = try length(&reader, small: 0, medium: 0xdc)
            return try array(&reader, size)
        case 0xde, 0xdf:
            let size = try length(&reader, small: 0, medium: 0xde)
            return try map(&reader, size)
        case 0xe0...0xff: return .int(Int64(Int8(bitPattern: tag)))
        default: throw WireError.unsupported
        }
    }

    public func hubFrame() -> Data {
        let data = encode()
        return Proto.varint(UInt64(data.count)) + data
    }

    public static func hubFrames(_ data: Data) throws -> [Self] {
        var reader = ByteReader(data)
        var values: [Self] = []
        while reader.remaining > 0 {
            let size = try reader.varint()
            guard size <= wireLimit else { throw WireError.limitExceeded }
            values.append(try decode(reader.take(Int(size))))
        }
        return values
    }
}
