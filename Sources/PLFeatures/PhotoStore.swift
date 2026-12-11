import CryptoKit
import Foundation
import PLAuth
import PLWire

public struct PhonePhoto: Identifiable, Sendable, Equatable, Codable {
    public let id: Int64
    public var name: String
    public var takenAt: Date
    public var modifiedAt: Date
    public var size: Int64
    public var width: Int?
    public var height: Int?
    public var mimeType: String?
    public var orientation: String?
    public var uri: String?
    public var checksum: Int64?
    public var thumbnailData: Data?

    public init(id: Int64, name: String, takenAt: Date, modifiedAt: Date, size: Int64,
                width: Int? = nil, height: Int? = nil, mimeType: String? = nil,
                orientation: String? = nil, uri: String? = nil, checksum: Int64? = nil,
                thumbnailData: Data? = nil) {
        self.id = id
        self.name = name
        self.takenAt = takenAt
        self.modifiedAt = modifiedAt
        self.size = size
        self.width = width
        self.height = height
        self.mimeType = mimeType
        self.orientation = orientation
        self.uri = uri
        self.checksum = checksum
        self.thumbnailData = thumbnailData
    }
}

package struct PhotoState: Codable, Sendable {
    package var photos: [Int64: PhonePhoto] = [:]
    package var cursor: Int64 = -1

    package init() {}

    package var snapshot: [PhonePhoto] {
        photos.values.sorted { ($0.takenAt, $0.modifiedAt, $0.id) > ($1.takenAt, $1.modifiedAt, $1.id) }
    }
}

package struct PhotoStore: Sendable {
    private let key: SymmetricKey
    private let url: URL

    package init(enrollment: Enrollment, directory: URL? = nil) throws {
        guard let partner = enrollment.partnerID else { throw EnrollmentError.notEnrolled }
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: enrollment.messagingStorageKey,
                                     salt: Data(partner.lowercased().utf8),
                                     info: Data("PhoneLinkMac photo cache v1".utf8),
                                     outputByteCount: 32)
        let folder = try directory ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("PhoneLinkMac", isDirectory: true)
            .appendingPathComponent("Photos", isDirectory: true)
        let name = SHA256.hash(data: Data((enrollment.deviceID + ":" + partner.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
        url = folder.appendingPathComponent(name).appendingPathExtension("sealed")
    }

    package func load() throws -> PhotoState {
        guard FileManager.default.fileExists(atPath: url.path) else { return PhotoState() }
        let bytes = try Data(contentsOf: url)
        let payload = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
        return try JSONDecoder().decode(PhotoState.self, from: payload)
    }

    package func save(_ value: PhotoState) throws {
        let data = try JSONEncoder().encode(value)
        guard let sealed = try AES.GCM.seal(data, using: key).combined else { throw WireError.malformed }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try sealed.write(to: url, options: .atomic)
    }

    package func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
