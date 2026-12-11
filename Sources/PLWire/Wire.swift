import Foundation

public enum WireError: Error, Equatable {
    case truncated, malformed, unsupported, limitExceeded
}

public let wireLimit = 16 * 1024 * 1024

public struct ByteReader {
    private let bytes: Data
    public private(set) var offset = 0
    public var remaining: Int { bytes.count - offset }

    public init(_ bytes: Data) { self.bytes = Data(bytes) }

    public mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw WireError.truncated }
        defer { offset += count }
        return bytes.subdata(in: offset ..< offset + count)
    }

    public mutating func byte() throws -> UInt8 {
        guard remaining > 0 else { throw WireError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func fixed<T: FixedWidthInteger>(_ type: T.Type, littleEndian: Bool = true) throws -> T {
        let data = try take(MemoryLayout<T>.size)
        let value = data.withUnsafeBytes { $0.loadUnaligned(as: T.self) }
        return littleEndian ? T(littleEndian: value) : T(bigEndian: value)
    }

    public mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            let next = try byte()
            guard shift < 63 || next <= 1 else { throw WireError.malformed }
            result |= UInt64(next & 127) << shift
            if next < 128 { return result }
        }
        throw WireError.malformed
    }

    public mutating func text(_ count: Int) throws -> String {
        guard let value = String(data: try take(count), encoding: .utf8) else { throw WireError.malformed }
        return value
    }
}

public func fixedBytes<T: FixedWidthInteger>(_ value: T, littleEndian: Bool = true) -> Data {
    var endian = littleEndian ? value.littleEndian : value.bigEndian
    return withUnsafeBytes(of: &endian) { Data($0) }
}

public enum Proto {
    public enum Value: Equatable, Sendable {
        case integer(UInt64), fixed64(UInt64), bytes(Data), fixed32(UInt32)
    }

    public struct Field: Equatable, Sendable {
        public let number: Int
        public let value: Value
        public init(_ number: Int, _ value: Value) { self.number = number; self.value = value }
    }

    public static func varint(_ value: UInt64) -> Data {
        var value = value
        var bytes = Data()
        while value >= 128 {
            bytes.append(UInt8(truncatingIfNeeded: value) | 128)
            value >>= 7
        }
        bytes.append(UInt8(value))
        return bytes
    }

    public static func encode(_ fields: [Field]) -> Data {
        var output = Data()
        for field in fields {
            let tag = UInt64(field.number) << 3
            switch field.value {
            case let .integer(value): output += varint(tag) + varint(value)
            case let .fixed64(value): output += varint(tag | 1) + fixedBytes(value)
            case let .bytes(value): output += varint(tag | 2) + varint(UInt64(value.count)) + value
            case let .fixed32(value): output += varint(tag | 5) + fixedBytes(value)
            }
        }
        return output
    }

    public static func decode(_ data: Data) throws -> [Field] {
        guard data.count <= wireLimit else { throw WireError.limitExceeded }
        var reader = ByteReader(data)
        var result: [Field] = []
        while reader.remaining > 0 {
            let tag = try reader.varint()
            let number = tag >> 3
            guard number > 0, number <= 0x1fffffff else { throw WireError.malformed }
            let value: Value
            switch tag & 7 {
            case 0: value = .integer(try reader.varint())
            case 1: value = .fixed64(try reader.fixed(UInt64.self))
            case 2:
                let count = try reader.varint()
                guard count <= reader.remaining else { throw WireError.truncated }
                value = .bytes(try reader.take(Int(count)))
            case 5: value = .fixed32(try reader.fixed(UInt32.self))
            default: throw WireError.unsupported
            }
            result.append(Field(Int(number), value))
        }
        return result
    }
}

public extension Array where Element == Proto.Field {
    func bytes(_ number: Int) -> Data? {
        for field in reversed() where field.number == number {
            if case let .bytes(value) = field.value { return value }
        }
        return nil
    }

    func integer(_ number: Int) -> UInt64? {
        for field in reversed() where field.number == number {
            if case let .integer(value) = field.value { return value }
        }
        return nil
    }
}

public struct DCGMessage: Sendable {
    public let headers: [String: String]
    public let body: Data

    public init(headers: [String: String], body: Data) {
        self.headers = headers
        self.body = body
    }

    public func encode(headerOrder: [String]? = nil) -> Data {
        let keys = headerOrder ?? headers.keys.sorted()
        var block = fixedBytes(UInt32(keys.count))
        for key in keys {
            for text in [key, headers[key] ?? ""] {
                let bytes = Data(text.utf8)
                block += fixedBytes(UInt32(bytes.count)) + bytes
            }
        }
        return Data([1]) + fixedBytes(UInt32(block.count)) + block + fixedBytes(UInt64(body.count)) + body
    }

    public static func decode(_ data: Data, allowUnderreportedHeaderSize: Bool = false) throws -> Self {
        guard data.count <= wireLimit else { throw WireError.limitExceeded }
        var reader = ByteReader(data)
        guard try reader.byte() == 1 else { throw WireError.unsupported }
        let headerSize = Int(try reader.fixed(UInt32.self))
        guard headerSize >= 4, reader.remaining >= 8, headerSize <= reader.remaining - 8 else {
            throw WireError.malformed
        }
        let headerEnd = reader.offset + headerSize
        let readEnd = allowUnderreportedHeaderSize ? data.count - 8 : headerEnd
        let count = Int(try reader.fixed(UInt32.self))
        guard count <= (readEnd - reader.offset) / 8 else { throw WireError.malformed }
        func readText(_ reader: inout ByteReader) throws -> String {
            guard readEnd - reader.offset >= 4 else { throw WireError.truncated }
            let size = Int(try reader.fixed(UInt32.self))
            guard size <= readEnd - reader.offset else { throw WireError.truncated }
            return try reader.text(size)
        }
        var headers: [String: String] = [:]
        for _ in 0 ..< count {
            let key = try readText(&reader)
            guard headers[key] == nil else { throw WireError.malformed }
            headers[key] = try readText(&reader)
        }
        guard reader.offset == headerEnd || (allowUnderreportedHeaderSize && reader.offset > headerEnd) else {
            throw WireError.malformed
        }
        let length = try reader.fixed(UInt64.self)
        guard length == reader.remaining else { throw WireError.malformed }
        return Self(headers: headers, body: try reader.take(Int(length)))
    }
}
