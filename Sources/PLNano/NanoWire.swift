import CommonCrypto
import CryptoKit
import Foundation
import PLWire

public struct URCPHeader: Equatable, Sendable {
    public let sequence: UInt16
    public let baseSequence: UInt16?
    public let acknowledged: UInt16?
    public let length: Int

    public static func decode(_ data: Data) throws -> Self {
        var reader = ByteReader(data)
        let flags = try reader.byte()
        let flags2 = try reader.byte()
        guard flags & 4 != 0, flags & ~UInt8(0x5d) == 0, flags2 & 0x0e == 0 else { throw WireError.unsupported }
        let ack: UInt16?
        if flags & 1 != 0 {
            ack = try reader.fixed(UInt16.self)
            _ = try reader.take(4)
            let count = Int(try reader.byte() & 15)
            _ = try reader.take(count)
        } else { ack = nil }
        if flags & 0x40 != 0 {
            guard ack != nil else { throw WireError.malformed }
            _ = try reader.byte()
        }
        if flags2 & 1 != 0 { _ = try reader.take(3) }
        let base = flags & 0x10 == 0 ? nil : try reader.fixed(UInt16.self)
        let sequence = try reader.fixed(UInt16.self)
        if flags & 8 != 0 {
            // Extended ACK: u16, a count byte, 4 bytes only when the count byte's high bit is set,
            // then a bitmap whose length is the low seven bits. During sustained Mac→phone traffic
            // the S25+ sent 0x92/0x95 (with the 4 bytes) and 0x15 (without), each leaving a 170-byte
            // Mux frame under this reading.
            _ = try reader.take(2)
            let count = try reader.byte()
            if count & 0x80 != 0 { _ = try reader.take(4) }
            _ = try reader.take(Int(count & 0x7f))
        }
        return Self(sequence: sequence, baseSequence: base, acknowledged: ack, length: reader.offset)
    }
}

/// Protects the ROC-zero Nano subset with a 16-byte authentication tag.
public struct NanoProtection: Sendable {
    private let key: SymmetricKey
    private let salt: Data

    public init(masterKey: Data, masterSalt: Data) throws {
        guard masterKey.count == 16, masterSalt.count == 14 else { throw WireError.malformed }
        func derive(_ label: UInt8) throws -> Data {
            var input = masterSalt + Data([0, 0])
            input[7] ^= label
            var output = Data(count: 16)
            var written = 0
            let status = output.withUnsafeMutableBytes { output in
                masterKey.withUnsafeBytes { key in
                    input.withUnsafeBytes { input in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                                key.baseAddress, key.count, nil, input.baseAddress, input.count,
                                output.baseAddress, output.count, &written)
                    }
                }
            }
            guard status == kCCSuccess, written == 16 else { throw WireError.malformed }
            return output
        }
        key = try SymmetricKey(data: derive(0))
        salt = try Data(derive(2).dropFirst(2))
    }

    private func nonce(_ header: Data) throws -> AES.GCM.Nonce {
        let header = Data(header)
        guard header.count == 12, header.first == 0x80 else { throw WireError.unsupported }
        let input = Data([0, 0]) + header[8..<12] + Data(repeating: 0, count: 4) + header[2..<4]
        return try AES.GCM.Nonce(data: Data(zip(input, salt).map { $0 ^ $1 }))
    }

    public func seal(header: Data, body: Data) throws -> Data {
        let box = try AES.GCM.seal(body, using: key, nonce: nonce(header), authenticating: header)
        return header + box.ciphertext + box.tag
    }

    public func open(_ packet: Data) throws -> (header: Data, body: Data) {
        guard packet.count >= 28 else { throw WireError.truncated }
        let header = Data(packet.prefix(12))
        let box = try AES.GCM.SealedBox(nonce: nonce(header), ciphertext: packet.dropFirst(12).dropLast(16),
                                        tag: packet.suffix(16))
        return (header, try AES.GCM.open(box, using: key, authenticating: header))
    }
}

public struct MuxMessageChunk: Sendable, Equatable {
    public let transaction: UInt32
    public let count: Int
    public let topicLength: Int
    public let totalLength: Int
    public let offset: Int
    public let data: Data
}

public enum MuxMessageFrame: Sendable, Equatable {
    case handshake
    case chunk(MuxMessageChunk)

    public static let handshakeBytes = Data([2, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0, 0, 0, 0])

    public static func encode(counter: UInt16, transaction: UInt32, topic: String, body: Data) throws -> Data {
        let topic = Data(topic.utf8)
        guard !topic.isEmpty, topic.count <= 1316, body.count <= 1316 - topic.count else { throw WireError.limitExceeded }
        let size = UInt32(topic.count + body.count)
        let fields: [UInt32] = [0, transaction, 1, UInt32(topic.count), UInt32(body.count), 0, size]
        var frame = fixedBytes(UInt16(3)) + fixedBytes(counter)
        frame += fixedBytes(UInt32(0)) + fixedBytes(UInt32(2)) + fixedBytes(28 + size)
        for field in fields { frame += fixedBytes(field) }
        return frame + topic + body + fixedBytes(counter &+ 1)
    }

    public static func decode(_ frame: Data) throws -> Self {
        if frame == handshakeBytes { return .handshake }
        var reader = ByteReader(frame)
        guard try reader.fixed(UInt16.self) == 3 else { throw WireError.malformed }
        let counter = try reader.fixed(UInt16.self)
        guard try reader.fixed(UInt32.self) == 0, try reader.fixed(UInt32.self) == 2 else { throw WireError.malformed }
        let length = Int(try reader.fixed(UInt32.self))
        guard length >= 29, length == reader.remaining - 2 else { throw WireError.malformed }
        _ = try reader.fixed(UInt32.self)
        let transaction = try reader.fixed(UInt32.self)
        let count = Int(try reader.fixed(UInt32.self))
        let topicLength = Int(try reader.fixed(UInt32.self))
        let bodyLength = Int(try reader.fixed(UInt32.self))
        let offset = Int(try reader.fixed(UInt32.self))
        let size = Int(try reader.fixed(UInt32.self))
        let total = topicLength + bodyLength
        guard total <= wireLimit, count <= 16_384 else { throw WireError.limitExceeded }
        guard count > 0, topicLength > 0, size == length - 28, offset + size <= total,
              count != 1 || (offset == 0 && size == total) else { throw WireError.malformed }
        let data = try reader.take(size)
        guard try reader.fixed(UInt16.self) == counter &+ 1 else { throw WireError.malformed }
        return .chunk(.init(transaction: transaction, count: count, topicLength: topicLength,
                            totalLength: total, offset: offset, data: data))
    }
}
