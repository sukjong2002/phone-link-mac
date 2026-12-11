import CryptoKit
import Foundation
import PLWire

public enum ContextProtection {
    public static func seal(_ payload: Data, key: Data, deviceID: UUID, expiresIn: Int,
                            entropy: Data? = nil) throws -> Data {
        guard key.count == 32, payload.count <= wireLimit else { throw WireError.limitExceeded }
        let entropy = entropy ?? Data((0..<6).map { _ in UInt8.random(in: 0...255) })
        guard entropy.count == 6 else { throw WireError.malformed }
        let lifetime = UInt64(clamping: max(0, min(0x1fffff, expiresIn)))
        let id = deviceID.uuid
        let deviceBits = (UInt64(id.12) << 24 | UInt64(id.13) << 16 | UInt64(id.14) << 8 | UInt64(id.15)) & 0x0fffffff
        let random = (entropy.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) })
            & ((1 << 47) - 1)
        let high = UInt32(lifetime << 11 | deviceBits >> 17)
        let low = deviceBits << 47 | random
        let nonce = try AES.GCM.Nonce(data: fixedBytes(high, littleEndian: false) + fixedBytes(low, littleEndian: false))
        let box = try AES.GCM.seal(payload, using: SymmetricKey(data: key), nonce: nonce)
        guard let combined = box.combined else { throw WireError.malformed }
        return combined
    }

    public static func open(_ envelope: Data, key: Data) throws -> Data {
        guard key.count == 32, envelope.count >= 28, envelope.count <= wireLimit + 28 else {
            throw WireError.malformed
        }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: envelope), using: SymmetricKey(data: key))
    }
}
