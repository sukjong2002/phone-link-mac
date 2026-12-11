import CommonCrypto
import CryptoKit
import Foundation
import PLWire
import zlib

public enum StunBinding {
    private static let cookie: UInt32 = 0x2112a442
    private static let headerSize = 20
    private static let bindingRequest: UInt16 = 0x0001
    private static let bindingSuccess: UInt16 = 0x0101
    private static let usernameAttr: UInt16 = 0x0006
    private static let integrityAttr: UInt16 = 0x0008
    private static let mappedAddressAttr: UInt16 = 0x0020
    private static let priorityAttr: UInt16 = 0x0024
    private static let useCandidateAttr: UInt16 = 0x0025
    private static let fingerprintAttr: UInt16 = 0x8028
    private static let controlledAttr: UInt16 = 0x8029
    private static let controllingAttr: UInt16 = 0x802a

    private static func attribute(_ type: UInt16, _ content: Data) -> Data {
        var data = fixedBytes(type, littleEndian: false)
        data += fixedBytes(UInt16(content.count), littleEndian: false)
        data += content
        let pad = (4 - (content.count % 4)) % 4
        if pad > 0 { data += Data(repeating: 0, count: pad) }
        return data
    }

    private static func authenticate(_ prefix: Data, password: String) -> Data {
        var adjusted = prefix
        let length = UInt16(prefix.count - headerSize + 24)
        adjusted[2] = UInt8(length >> 8)
        adjusted[3] = UInt8(truncatingIfNeeded: length)
        var hmac = HMAC<Insecure.SHA1>(key: SymmetricKey(data: Data(password.utf8)))
        hmac.update(data: adjusted)
        return Data(hmac.finalize())
    }

    private static func encode(type: UInt16, transactionId: Data, password: String, attributes: [Data]) -> Data {
        var header = fixedBytes(type, littleEndian: false)
        header += fixedBytes(UInt16(0), littleEndian: false) // placeholder
        header += fixedBytes(cookie, littleEndian: false)
        header += transactionId
        var body = header
        for attr in attributes { body += attr }
        let signed = body + attribute(integrityAttr, authenticate(body, password: password))
        var finalData = signed
        let finalLength = UInt16(signed.count - headerSize + 8)
        finalData[2] = UInt8(finalLength >> 8)
        finalData[3] = UInt8(truncatingIfNeeded: finalLength)

        var crc = UInt32(crc32(0, nil, 0))
        finalData.withUnsafeBytes { ptr in
            crc = UInt32(crc32(uLong(crc), ptr.bindMemory(to: Bytef.self).baseAddress, uInt(finalData.count)))
        }
        let crcBytes = fixedBytes(crc ^ 0x5354554e, littleEndian: false)
        return finalData + attribute(fingerprintAttr, crcBytes)
    }

    public static func encodeIceBindingRequest(
        localUfrag: String,
        remoteUfrag: String,
        remotePassword: String,
        candidatePriority: UInt32,
        isControlling: Bool,
        tieBreaker: UInt64,
        nominate: Bool = false,
        transactionId: Data = Data((0..<12).map { _ in UInt8.random(in: 0...255) })
    ) -> Data {
        let user = Data((remoteUfrag + ":" + localUfrag).utf8)
        let priority = fixedBytes(candidatePriority, littleEndian: false)
        let roleBody = fixedBytes(tieBreaker, littleEndian: false)
        var attributes = [
            attribute(usernameAttr, user),
            attribute(priorityAttr, priority),
            attribute(isControlling ? controllingAttr : controlledAttr, roleBody)
        ]
        if nominate {
            attributes.append(attribute(useCandidateAttr, Data()))
        }
        return encode(type: bindingRequest, transactionId: transactionId, password: remotePassword, attributes: attributes)
    }

    public static func decodeIceBindingSuccess(
        packet: Data,
        transactionId: Data,
        remotePassword: String
    ) throws -> (address: String, port: Int) {
        guard packet.count >= headerSize else { throw WireError.truncated }
        var reader = ByteReader(packet)
        let type = try reader.fixed(UInt16.self, littleEndian: false)
        guard type == bindingSuccess else { throw WireError.unsupported }
        let length = Int(try reader.fixed(UInt16.self, littleEndian: false))
        guard length == packet.count - headerSize else { throw WireError.malformed }
        guard try reader.fixed(UInt32.self, littleEndian: false) == cookie else { throw WireError.malformed }
        let txId = try reader.take(12)
        guard txId == transactionId else { throw WireError.malformed }

        var attributes: [UInt16: Data] = [:]
        while reader.remaining > 0 {
            guard reader.remaining >= 4 else { throw WireError.malformed }
            let kind = try reader.fixed(UInt16.self, littleEndian: false)
            let size = Int(try reader.fixed(UInt16.self, littleEndian: false))
            let pad = (4 - (size % 4)) % 4
            guard reader.remaining >= size + pad else { throw WireError.truncated }
            let body = try reader.take(size)
            _ = try reader.take(pad)
            attributes[kind] = body
        }

        guard let mapped = attributes[mappedAddressAttr], mapped.count == 8, mapped[1] == 1 else {
            throw WireError.malformed
        }
        var mappedReader = ByteReader(mapped)
        _ = try mappedReader.take(2)
        let portVal = try mappedReader.fixed(UInt16.self, littleEndian: false) ^ UInt16(cookie >> 16)
        let octetVal = try mappedReader.fixed(UInt32.self, littleEndian: false) ^ cookie
        let o1 = (octetVal >> 24) & 0xff
        let o2 = (octetVal >> 16) & 0xff
        let o3 = (octetVal >> 8) & 0xff
        let o4 = octetVal & 0xff
        let ip = String(o1) + "." + String(o2) + "." + String(o3) + "." + String(o4)
        return (ip, Int(portVal))
    }
}
