import CryptoKit
import Foundation
import PLAuth
import PLWire

public struct PhoneAppInfo: Codable, Sendable, Equatable {
    public let id: Int64
    public let packageName: String
    public let appName: String
    public let appVersion: String?
    public let favoriteRank: Int64
    public var iconData: Data
    public let checksum: Int64
    public let lastUpdatedSeconds: Int64?
    public let lastUpdatedNanos: Int32?

    public init(
        id: Int64,
        packageName: String,
        appName: String,
        appVersion: String? = nil,
        favoriteRank: Int64 = 0,
        iconData: Data = Data(),
        checksum: Int64 = 0,
        lastUpdatedSeconds: Int64? = nil,
        lastUpdatedNanos: Int32? = nil
    ) {
        self.id = id
        self.packageName = packageName
        self.appName = appName
        self.appVersion = appVersion
        self.favoriteRank = favoriteRank
        self.iconData = iconData
        self.checksum = checksum
        self.lastUpdatedSeconds = lastUpdatedSeconds
        self.lastUpdatedNanos = lastUpdatedNanos
    }
}

public enum PhoneAppSyncOp: Sendable, Equatable {
    case upsert(PhoneAppInfo)
    case delete(Int64)
}

public struct PhoneAppsResponse: Sendable, Equatable {
    public let status: Int
    public let sequence: Int64?
    public let operations: [PhoneAppSyncOp]

    public init(status: Int, sequence: Int64?, operations: [PhoneAppSyncOp]) {
        self.status = status
        self.sequence = sequence
        self.operations = operations
    }
}

package enum PhoneAppsApplyOutcome: Equatable {
    case applied(upserts: Int, deletes: Int)
    case unchanged
    case nonOK(Int)
    case regression
}

package enum PhoneAppsWire {
    static let maxOperations = 100_000
    static let maxRecordBytes = 4 * 1024 * 1024

    package static func decodeResponse(_ data: Data) throws -> PhoneAppsResponse {
        let fields = try Proto.decode(data)
        let status = fields.integer(1).map { Int(Int32(truncatingIfNeeded: $0)) } ?? 0
        guard status == 1 else {
            return PhoneAppsResponse(status: status, sequence: nil, operations: [])
        }

        let metadataBytes = try mergedBytes(fields, number: 2)
        var sequence: Int64?
        if let metadataBytes {
            let metaFields = try Proto.decode(metadataBytes)
            for field in metaFields where field.number == 1 {
                guard case let .bytes(entryBytes) = field.value else { throw WireError.malformed }
                let entry = try Proto.decode(entryBytes)
                let contentType = try utf8String(entry, number: 1) ?? ""
                guard contentType == "phoneApps" else { continue }
                guard sequence == nil else { throw WireError.malformed }
                sequence = try signedInt64(entry, number: 2) ?? 0
            }
        }
        guard let sequence else { throw WireError.malformed }

        var syncBytes: [Data] = []
        for field in fields where field.number == 3 {
            guard case let .bytes(raw) = field.value else { throw WireError.malformed }
            syncBytes.append(raw)
        }
        guard syncBytes.count <= maxOperations else { throw WireError.limitExceeded }

        let operations = try syncBytes.map { raw -> PhoneAppSyncOp in
            let syncFields = try Proto.decode(raw)
            guard let oneof = try readOneof(syncFields, numbers: [1, 2]) else {
                throw WireError.malformed
            }
            let inner = try Proto.decode(oneof.bytes)
            if oneof.number == 2 {
                let id = try signedInt64(inner, number: 1) ?? 0
                return .delete(id)
            }
            guard let recordBytes = try mergedBytes(inner, number: 1) else {
                throw WireError.malformed
            }
            guard recordBytes.count <= maxRecordBytes else { throw WireError.limitExceeded }
            return .upsert(try decodePhoneApp(recordBytes))
        }
        return PhoneAppsResponse(status: status, sequence: sequence, operations: operations)
    }

    package static func decodeSyncPublication(_ body: Data) throws -> [(contentType: String, sequence: Int64)]? {
        let envelope = try Proto.decode(body)
        guard envelope.integer(1) == 7 else { return nil }
        guard let payload = envelope.bytes(4) else { return [] }
        let pubSub = try Proto.decode(payload)
        guard let additional = pubSub.bytes(2), !additional.isEmpty else { return [] }
        let syncMessage = try Proto.decode(additional)
        var result: [(contentType: String, sequence: Int64)] = []
        for field in syncMessage where field.number == 1 {
            guard case let .bytes(entryBytes) = field.value else { throw WireError.malformed }
            let entry = try Proto.decode(entryBytes)
            let contentType = try utf8String(entry, number: 1) ?? ""
            let sequence = try signedInt64(entry, number: 2) ?? 0
            result.append((contentType, sequence))
        }
        return result
    }

    private static func decodePhoneApp(_ data: Data) throws -> PhoneAppInfo {
        let fields = try Proto.decode(data)
        var id: Int64 = 0
        var packageName = ""
        var appName = ""
        var appVersion: String?
        var favoriteRank: Int64 = 0
        var iconData = Data()
        var checksum: Int64 = 0
        var tsParts: [Data] = []

        for field in fields {
            switch field.number {
            case 1:
                guard case let .integer(v) = field.value else { throw WireError.malformed }
                id = Int64(bitPattern: v)
            case 2:
                guard case let .bytes(v) = field.value,
                      let text = String(data: v, encoding: .utf8) else { throw WireError.malformed }
                packageName = text
            case 3:
                guard case let .bytes(v) = field.value else { throw WireError.malformed }
                tsParts.append(v)
            case 4:
                guard case let .bytes(v) = field.value,
                      let text = String(data: v, encoding: .utf8) else { throw WireError.malformed }
                appName = text
            case 5:
                guard case let .bytes(v) = field.value,
                      let text = String(data: v, encoding: .utf8) else { throw WireError.malformed }
                appVersion = text
            case 6:
                guard case let .integer(v) = field.value else { throw WireError.malformed }
                favoriteRank = Int64(bitPattern: v)
            case 7:
                guard case let .bytes(v) = field.value else { throw WireError.malformed }
                iconData = v
            case 8:
                guard case let .integer(v) = field.value else { throw WireError.malformed }
                checksum = Int64(bitPattern: v)
            default:
                break
            }
        }

        var seconds: Int64?
        var nanos: Int32?
        if !tsParts.isEmpty {
            let merged = tsParts.count == 1 ? tsParts[0] : tsParts.reduce(into: Data(), +=)
            let tsFields = try Proto.decode(merged)
            seconds = try signedInt64(tsFields, number: 1) ?? 0
            if let rawNanos = try signedInt64(tsFields, number: 2) {
                nanos = Int32(truncatingIfNeeded: rawNanos)
            } else {
                nanos = 0
            }
        }
        return PhoneAppInfo(
            id: id,
            packageName: packageName,
            appName: appName,
            appVersion: appVersion,
            favoriteRank: favoriteRank,
            iconData: iconData,
            checksum: checksum,
            lastUpdatedSeconds: seconds,
            lastUpdatedNanos: nanos
        )
    }

    private static func utf8String(_ fields: [Proto.Field], number: Int) throws -> String? {
        var result: String?
        for field in fields where field.number == number {
            guard case let .bytes(raw) = field.value,
                  let text = String(data: raw, encoding: .utf8) else { throw WireError.malformed }
            result = text
        }
        return result
    }

    private static func signedInt64(_ fields: [Proto.Field], number: Int) throws -> Int64? {
        var result: Int64?
        for field in fields where field.number == number {
            guard case let .integer(raw) = field.value else { throw WireError.malformed }
            result = Int64(bitPattern: raw)
        }
        return result
    }

    private static func mergedBytes(_ fields: [Proto.Field], number: Int) throws -> Data? {
        var parts: [Data] = []
        for field in fields where field.number == number {
            guard case let .bytes(raw) = field.value else { throw WireError.malformed }
            parts.append(raw)
        }
        guard !parts.isEmpty else { return nil }
        return parts.count == 1 ? parts[0] : parts.reduce(into: Data(), +=)
    }

    private static func readOneof(_ fields: [Proto.Field], numbers: [Int]) throws -> (number: Int, bytes: Data)? {
        var current: Int?
        var parts: [Data] = []
        for field in fields where numbers.contains(field.number) {
            guard case let .bytes(raw) = field.value else { throw WireError.malformed }
            if field.number != current {
                current = field.number
                parts = []
            }
            parts.append(raw)
        }
        guard let current else { return nil }
        let bytes = parts.count == 1 ? parts[0] : parts.reduce(into: Data(), +=)
        return (current, bytes)
    }
}

package struct PhoneAppsState: Codable, Sendable {
    static let maxRecords = 20_000
    static let maxTotalBytes = 128 * 1024 * 1024

    package var cursor: Int64 = -1
    package var records: [Int64: PhoneAppInfo] = [:]
    package var byPackage: [String: PhoneAppInfo] = [:]
    private var totalIconBytes = 0

    package init() {}

    enum CodingKeys: String, CodingKey { case cursor, apps }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try c.decodeIfPresent(Int64.self, forKey: .cursor) ?? -1
        let apps = try c.decodeIfPresent([PhoneAppInfo].self, forKey: .apps) ?? []
        for app in apps {
            records[app.id] = app
        }
        rebuildIndex()
    }

    package func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cursor, forKey: .cursor)
        let apps = records.values.sorted { $0.id < $1.id }
        try c.encode(apps, forKey: .apps)
    }

    private mutating func rebuildIndex() {
        var packageMap: [String: PhoneAppInfo] = [:]
        var total = 0
        for app in records.values {
            total += app.iconData.count
            guard !app.packageName.isEmpty else { continue }
            if let existing = packageMap[app.packageName] {
                if !app.iconData.isEmpty && (existing.iconData.isEmpty || app.id > existing.id) {
                    packageMap[app.packageName] = app
                }
            } else {
                packageMap[app.packageName] = app
            }
        }
        byPackage = packageMap
        totalIconBytes = total
    }

    package mutating func apply(_ response: PhoneAppsResponse) throws -> PhoneAppsApplyOutcome {
        guard response.status == 1 else { return .nonOK(response.status) }
        guard let sequence = response.sequence else { throw WireError.malformed }
        if sequence < cursor { return .regression }
        if sequence == cursor { return .unchanged }

        var next = records
        var nextBytes = totalIconBytes
        var upserts = 0
        var deletes = 0
        for op in response.operations {
            switch op {
            case let .upsert(rawItem):
                var item = rawItem
                if let existing = next[item.id] {
                    if item.iconData.isEmpty, item.checksum == existing.checksum {
                        item.iconData = existing.iconData
                    }
                    nextBytes -= existing.iconData.count
                }
                next[item.id] = item
                nextBytes += item.iconData.count
                upserts += 1
            case let .delete(id):
                if let removed = next.removeValue(forKey: id) {
                    nextBytes -= removed.iconData.count
                    deletes += 1
                }
            }
        }
        guard next.count <= Self.maxRecords, nextBytes <= Self.maxTotalBytes else {
            throw WireError.limitExceeded
        }
        records = next
        cursor = sequence
        rebuildIndex()
        return .applied(upserts: upserts, deletes: deletes)
    }
}

package struct PhoneAppsStore: Sendable {
    private let key: SymmetricKey
    private let url: URL

    package init(enrollment: Enrollment, directory: URL? = nil) throws {
        guard let partner = enrollment.partnerID else { throw EnrollmentError.notEnrolled }
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: enrollment.messagingStorageKey,
            salt: Data(partner.lowercased().utf8),
            info: Data("PhoneLinkMac phoneapps cache v1".utf8),
            outputByteCount: 32
        )
        let folder = try directory ?? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        .appendingPathComponent("PhoneLinkMac", isDirectory: true)
        .appendingPathComponent("PhoneApps", isDirectory: true)
        let name = SHA256.hash(data: Data((enrollment.deviceID + ":" + partner.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
        url = folder.appendingPathComponent(name).appendingPathExtension("sealed")
    }

    package func load() throws -> PhoneAppsState {
        guard FileManager.default.fileExists(atPath: url.path) else { return PhoneAppsState() }
        let bytes = try Data(contentsOf: url)
        let payload = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
        return try PropertyListDecoder().decode(PhoneAppsState.self, from: payload)
    }

    package func save(_ value: PhoneAppsState) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        guard let sealed = try AES.GCM.seal(data, using: key).combined else { throw WireError.malformed }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try sealed.write(to: url, options: .atomic)
    }

    package func clear() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
