import Foundation
import OSLog
import PLWire

private let thumbnailLog = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Thumbnail")

public struct PhoneFile: Identifiable, Sendable, Equatable {
    public var id: String { uri }
    public let remoteID: Int64
    public let uri: String
    public let name: String
    public let path: String
    public let size: Int64
    public let checksum: Int64
    public let isDirectory: Bool
    public let modifiedAt: Date?

    public var folderComponents: [String] {
        var parts = path.split(separator: "/").map(String.init)
        if parts.last == name { parts.removeLast() }
        return parts
    }

    public var isCameraPhoto: Bool {
        guard !isDirectory else { return false }
        let folders = folderComponents.map { $0.lowercased() }
        return folders.suffix(2).elementsEqual(["dcim", "camera"])
            || folders.suffix(2).elementsEqual(["pictures", "screenshots"])
    }
}

public enum PhoneFileError: LocalizedError, Equatable {
    case busy, rejected(UInt64), restartLimit, incomplete, unsupportedSize, directConnectionRequired
    case deliveryUnconfirmed

    public var errorDescription: String? {
        switch self {
        case .busy:
            PLL10n.string("error.file.busy", fallback: "Another file operation is already in progress.")
        case let .rejected(status):
            PLL10n.format("error.file.rejected", fallback: "Your phone rejected the file request (%@).", String(status))
        case .restartLimit:
            PLL10n.string("error.file.restartLimit", fallback: "Your phone repeatedly reset the file list.")
        case .incomplete:
            PLL10n.string("error.file.incomplete", fallback: "Could not finish receiving the file from your phone.")
        case .unsupportedSize:
            PLL10n.string("error.file.unsupportedSize", fallback: "This file exceeds the supported size limit.")
        case .directConnectionRequired:
            PLL10n.string("error.file.directConnectionRequired", fallback: "A direct connection to your phone is required for this action.")
        case .deliveryUnconfirmed:
            PLL10n.string("error.file.deliveryUnconfirmed", fallback: "Did not receive save confirmation from your phone. Check the Downloads folder on your phone.")
        }
    }
}

public actor PhoneFileCatalog {
    public struct Snapshot: Sendable {
        public let files: [PhoneFile]
        public let hasMore: Bool
        public let capacityReached: Bool
    }

    package typealias Request = @Sendable (Data, Int) async throws -> [Proto.Field]
    private let request: Request
    private var files: [String: PhoneFile] = [:]
    private var token: Data? = Data()
    private var index: UInt64 = 0
    private var capacityReached = false
    private var loading = false
    private var activeThumbnails = 0
    private var thumbnails: [String: (checksum: Int64, image: Data)] = [:]

    package init(request: @escaping Request) { self.request = request }

    public var snapshot: Snapshot {
        Snapshot(files: Array(files.values), hasMore: token != nil, capacityReached: capacityReached)
    }

    public func loadNext(reset: Bool = false) async throws -> Snapshot {
        guard !loading else { throw PhoneFileError.busy }
        loading = true
        defer { loading = false }
        if reset { resetPages() }
        for attempt in 0...2 {
            guard let token else { break }
            let id = Data(UUID().uuidString.utf8)
            let query = Proto.encode([.init(1, .integer(1)), .init(2, .integer(UInt64.max)),
                                      .init(3, .integer(0)), .init(4, .integer(1)), .init(5, .bytes(token))])
            let response = try await request(Proto.encode([.init(2, .bytes(query)), .init(4, .bytes(id))]), 120)
            try Task.checkCancellation()
            guard response.bytes(5) == id else { throw WireError.malformed }
            let status = response.integer(1) ?? 0
            if status == 12 {
                guard attempt < 2 else { throw PhoneFileError.restartLimit }
                resetPages()
                continue
            }
            guard status == 1 else { throw PhoneFileError.rejected(status) }
            guard let sync = response.bytes(3),
                  let full = try Proto.decode(sync).bytes(1) else { throw WireError.malformed }
            let fields = try Proto.decode(full)
            guard (fields.integer(6) ?? 0) == index else {
                guard attempt < 2 else { throw PhoneFileError.restartLimit }
                resetPages()
                continue
            }
            let nextToken = fields.integer(4) == 1 ? fields.bytes(5) : nil
            if fields.integer(4) == 1 {
                guard let nextToken, !nextToken.isEmpty, nextToken != token else { throw WireError.malformed }
            }
            let page = try fields.filter { $0.number == 1 }.map { field -> PhoneFile in
                guard case let .bytes(bytes) = field.value else { throw WireError.malformed }
                return try Self.metadata(bytes)
            }
            for file in page { files[file.id] = file }
            self.token = nextToken
            index += 1
            capacityReached = capacityReached || fields.integer(3) == 1
            break
        }
        return snapshot
    }

    private func resetPages() {
        files.removeAll()
        index = 0
        token = Data()
        capacityReached = false
    }

    private static func metadata(_ bytes: Data) throws -> PhoneFile {
        let values = try Proto.decode(bytes)
        guard let uriBytes = values.bytes(2), let uri = String(data: uriBytes, encoding: .utf8), !uri.isEmpty,
              let nameBytes = values.bytes(3), let name = String(data: nameBytes, encoding: .utf8), !name.isEmpty,
              let path = String(data: values.bytes(4) ?? Data(), encoding: .utf8),
              let size = Int64(exactly: values.integer(6) ?? 0),
              (values.integer(10) ?? 0) <= 1 else { throw WireError.malformed }
        let stamp = try values.bytes(8).map(Proto.decode)
        let date = stamp.map {
            Date(timeIntervalSince1970: Double(Int64(bitPattern: $0.integer(1) ?? 0))
                + Double($0.integer(2) ?? 0) / 1_000_000_000)
        }
        return PhoneFile(remoteID: Int64(bitPattern: values.integer(1) ?? 0), uri: uri, name: name,
                         path: path, size: size, checksum: Int64(bitPattern: values.integer(9) ?? 0),
                         isDirectory: values.integer(10) == 1, modifiedAt: date)
    }

    public func thumbnail(for file: PhoneFile) async throws -> Data {
        guard !file.isDirectory else { throw WireError.malformed }
        while activeThumbnails >= 4 { try await Task.sleep(for: .milliseconds(30)) }
        try Task.checkCancellation()
        if let cached = thumbnails[file.id], cached.checksum == file.checksum { return cached.image }
        activeThumbnails += 1
        defer { activeThumbnails -= 1 }
        let id = Data(UUID().uuidString.utf8)
        let query = Proto.encode([.init(1, .bytes(Data(file.uri.utf8))),
                                  .init(2, .integer(UInt64(bitPattern: file.checksum))),
                                  .init(3, .integer(128)), .init(4, .integer(128)), .init(5, .bytes(id))])
        let response: [Proto.Field]
        do {
            response = try await request(Proto.encode([.init(1, .bytes(query)), .init(4, .bytes(id))]), 30)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            thumbnailLog.error("Thumbnail transport failed: \(String(describing: type(of: error)), privacy: .public)")
            throw error
        }
        // The authenticated DCG response is already matched to this request.
        // Some phones omit the optional inner ID on thumbnail replies.
        if let responseID = response.bytes(5), responseID != id {
            thumbnailLog.error("Thumbnail response ID mismatch")
            throw WireError.malformed
        }
        let status = response.integer(1) ?? 0
        guard status == 1 else { throw PhoneFileError.rejected(status) }
        let thumbnail = try response.bytes(2).map(Proto.decode) ?? []
        let image = thumbnail.bytes(2) ?? Data()
        guard !image.isEmpty, image.count <= 512 * 1024 else {
            thumbnailLog.error("Thumbnail response has \(image.count, privacy: .public) image bytes: status \(thumbnail.integer(3) ?? 0, privacy: .public)")
            throw PhoneFileError.incomplete
        }
        if thumbnails.count >= 200, let first = thumbnails.keys.first { thumbnails.removeValue(forKey: first) }
        thumbnails[file.id] = (file.checksum, image)
        return image
    }
}
