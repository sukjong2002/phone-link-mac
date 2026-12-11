import Foundation
import PLWire

public enum NanoBlob: Sendable, Equatable {
    case start(name: String, size: UInt64)
    case chunk(name: String, size: UInt64, blockIndex: UInt64, blockSize: UInt32, offset: UInt32, transaction: UInt32, bytes: Data)
    case close(name: String, status: UInt32)
    case queue(name: String, depth: UInt32)

    public var name: String {
        switch self {
        case let .start(name, _), let .chunk(name, _, _, _, _, _, _),
             let .close(name, _), let .queue(name, _): name
        }
    }

    static let handshake = Data([2, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 8, 0, 0, 0,
                                 2, 0, 0, 0, 3, 0, 0, 0, 0, 0])

    package static func decode(_ frame: Data) throws -> (UInt16, Self) {
        var reader = ByteReader(frame)
        guard try reader.fixed(UInt16.self) == 3 else { throw WireError.malformed }
        let counter = try reader.fixed(UInt16.self)
        guard try reader.fixed(UInt32.self) == 0 else { throw WireError.malformed }
        let kind = try reader.fixed(UInt32.self)
        let length = Int(try reader.fixed(UInt32.self))
        guard length == reader.remaining - 2 else { throw WireError.malformed }
        var body = ByteReader(try reader.take(length))
        guard try reader.fixed(UInt16.self) == counter &+ 1 else { throw WireError.malformed }

        func streamName(_ reader: inout ByteReader) throws -> String {
            let name = try reader.text(Int(reader.fixed(UInt32.self)))
            guard !name.isEmpty, !name.utf8.contains(0) else { throw WireError.malformed }
            return name
        }

        let item: Self
        switch kind {
        case 2:
            guard try body.fixed(UInt32.self) == 0 else { throw WireError.malformed }
            let transaction = try body.fixed(UInt32.self)
            let index = try body.fixed(UInt64.self)
            let size = try body.fixed(UInt64.self)
            let name = try streamName(&body)
            let blockSize = try body.fixed(UInt32.self)
            let offset = try body.fixed(UInt32.self)
            let count = try body.fixed(UInt32.self)
            guard count > 0, offset <= blockSize, count <= blockSize - offset else { throw WireError.malformed }
            item = .chunk(name: name, size: size, blockIndex: index, blockSize: blockSize, offset: offset,
                          transaction: transaction, bytes: try body.take(Int(count)))
        case 3, 5:
            let value = try body.fixed(UInt32.self)
            let name = try streamName(&body)
            item = kind == 3 ? .close(name: name, status: value) : .queue(name: name, depth: value)
        case 4:
            let size = try body.fixed(UInt64.self)
            item = .start(name: try streamName(&body), size: size)
        default: throw WireError.unsupported
        }
        guard body.remaining == 0 else { throw WireError.malformed }
        return (counter, item)
    }

    func encode(counter: UInt16) throws -> Data {
        let name = Data(name.utf8)
        guard !name.isEmpty, !name.contains(0), name.count <= 1300 else { throw WireError.limitExceeded }
        let encodedName = fixedBytes(UInt32(name.count)) + name
        let kind: UInt32
        let body: Data
        switch self {
        case let .start(_, size):
            kind = 4
            body = fixedBytes(size) + encodedName
        case let .chunk(_, size, index, blockSize, offset, transaction, bytes):
            guard !bytes.isEmpty, bytes.count <= 1300 - name.count,
                  offset <= blockSize, bytes.count <= blockSize - offset else { throw WireError.limitExceeded }
            kind = 2
            body = fixedBytes(UInt32(0)) + fixedBytes(transaction) + fixedBytes(index) + fixedBytes(size)
                + encodedName + fixedBytes(blockSize) + fixedBytes(offset) + fixedBytes(UInt32(bytes.count)) + bytes
        case let .close(_, status):
            kind = 3
            body = fixedBytes(status) + encodedName
        case let .queue(_, depth):
            kind = 5
            body = fixedBytes(depth) + encodedName
        }
        return fixedBytes(UInt16(3)) + fixedBytes(counter) + fixedBytes(UInt32(0)) + fixedBytes(kind)
            + fixedBytes(UInt32(body.count)) + body + fixedBytes(counter &+ 1)
    }
}
