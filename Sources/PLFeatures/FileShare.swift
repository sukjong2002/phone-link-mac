import Foundation
import OSLog
import PLNano
import PLWire

private let shareLog = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "FileShare")

package enum FileShare {
    package static let receiveScenario = "fileShare_2B0F3A34-0C30-4CC0-8165-87FC30DB1E35"
    package static let sendScenario = "fileShare_FDF73A34-0C30-4CC0-8165-87FC30DB1E35"
    static let initPath = "/fileshare_android2cdeh_phase1"

    private enum FileStatus: UInt64 {
        case notStarted = 1
        case completed = 3
    }

    private struct Entry: Sendable {
        let id: String
        let name: String
        let size: UInt64

        func encoded(status: FileStatus) -> Proto.Field {
            .init(5, .bytes(Proto.encode([.init(1, .bytes(Data(id.utf8))), .init(2, .bytes(Data(name.utf8))),
                                         .init(3, .integer(size)), .init(5, .integer(status.rawValue))])))
        }

        var manifest: Proto.Field {
            let key = Data(id.utf8)
            let value = Proto.encode([.init(1, .bytes(key)), .init(2, .integer(size))])
            return .init(1, .bytes(Proto.encode([.init(1, .bytes(key)), .init(2, .bytes(value))])))
        }
    }

    static func initResponse(_ request: [Proto.Field], available: Bool) -> Data {
        guard available else { return Proto.encode([.init(2, .integer(2))]) }
        var reply: [Proto.Field] = []
        if let id = incomingID(request) {
            reply = [.init(1, .bytes(Data(id.utf8))), .init(2, .integer(1))]
        } else {
            reply = [.init(2, .integer(request.bytes(3)?.isEmpty != false ? 3 : 2))]
        }
        return Proto.encode([.init(1, .bytes(Proto.encode(reply))), .init(2, .integer(1))])
    }

    static func incomingID(_ request: [Proto.Field]) -> String? {
        guard let bytes = request.bytes(3), let fields = try? Proto.decode(bytes),
              let id = string(fields, 1), !id.isEmpty, id.utf8.count <= 128 else { return nil }
        return id
    }

    private static func topic(_ scenario: String) -> String {
        "/\(scenario)/NamedStreams/fileTransfer/platform"
    }

    private static func string(_ fields: [Proto.Field], _ number: Int) -> String? {
        fields.bytes(number).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func safeName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasSuffix("."), !name.hasSuffix(" "),
              !name.utf8.contains(where: { $0 < 32 || "\\/:*?\"<>|".utf8.contains($0) }) else { return false }
        let reserved = ["con", "prn", "aux", "nul"] + (1...9).flatMap { ["com\($0)", "lpt\($0)"] }
        return !reserved.contains(name.split(separator: ".").first?.lowercased() ?? "")
    }

    package static func receive(over nano: NanoUdpSession, stream: NanoUdpSession.NamedStreams, directory: URL) async throws -> [URL] {
        let route = topic(stream.scenario)
        let message = try await nano.receive(stream, timeout: .seconds(30)) { event in
            if case let .message(topic, _) = event { return topic == route }
            return false
        }
        guard case let .message(_, body) = message else { throw WireError.malformed }
        let fields = try Proto.decode(body)
        guard let id = string(fields, 1), !id.isEmpty, id.utf8.count <= 128,
              string(fields, 2) == "FileTransferToPc" else { throw WireError.malformed }
        let entries = try fields.filter { $0.number == 5 }.map { field -> Entry in
            guard case let .bytes(bytes) = field.value else { throw WireError.malformed }
            let item = try Proto.decode(bytes)
            guard let key = string(item, 1), !key.isEmpty, key.utf8.count <= 128,
                  let name = string(item, 2), safeName(name), let size = item.integer(3),
                  size > 0, size <= FileDownload.maxSize else { throw WireError.malformed }
            return Entry(id: key, name: name, size: size)
        }
        guard (1...64).contains(entries.count), Set(entries.map(\.id)).count == entries.count,
              Set(entries.map { $0.name.lowercased() }).count == entries.count else { throw WireError.malformed }
        shareLog.log("Incoming file share metadata received: \(entries.count, privacy: .public) files")
        return try await withThrowingTaskGroup(of: [URL].self) { group in
            group.addTask {
                var saved: [URL] = []
                for entry in entries {
                    try Task.checkCancellation()
                    let url = try await FileDownload.receive(name: entry.name, streamID: entry.id, size: entry.size,
                                                             over: nano, stream: stream, directory: directory)
                    saved.append(url)
                }
                return saved
            }
            group.addTask {
                _ = try await nano.receive(stream, timeout: .seconds(300)) { event in
                    guard case let .message(topic, bytes) = event, topic == route,
                          let fields = try? Proto.decode(bytes) else { return false }
                    return string(fields, 1) == id && string(fields, 2) == "FileTransferToPcCancel"
                }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            guard let saved = try await group.next() else { throw PhoneFileError.incomplete }
            let response = Proto.encode([.init(1, .bytes(Data(id.utf8))),
                .init(2, .bytes(Data("FileTransferToPcCompleted".utf8))), .init(4, .integer(UInt64(saved.count)))]
                + entries.map { $0.encoded(status: .completed) })
            try await nano.send(stream, topic: route, body: response)
            shareLog.log("Incoming file share completion sent: \(saved.count, privacy: .public) files, fileStatus=3")
            return saved
        }
    }

    package static func send(_ urls: [URL], over nano: NanoUdpSession, stream: NanoUdpSession.NamedStreams) async throws {
        guard (1...64).contains(urls.count) else { throw WireError.limitExceeded }
        let entries = try urls.map { url -> Entry in
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            let name = url.lastPathComponent
            guard url.isFileURL, safeName(name), info.isRegularFile == true, let size = info.fileSize,
                  size > 0, UInt64(size) <= FileDownload.maxSize else { throw PhoneFileError.unsupportedSize }
            return Entry(id: UUID().uuidString, name: name, size: UInt64(size))
        }
        guard Set(entries.map { $0.name.lowercased() }).count == entries.count else { throw WireError.malformed }

        let transferID = UUID().uuidString
        let route = topic(stream.scenario)
        let manifest = "/\(stream.scenario)/Manifest"
        let ack = manifest + "Ack"
        let request = manifest + "Request"
        let start = Proto.encode([.init(1, .bytes(Data(transferID.utf8))),
                                  .init(2, .bytes(Data("FileTransferToPhone".utf8))),
                                  .init(3, .bytes(Data("PhoneLinkMac".utf8))), .init(7, .integer(1)), .init(8, .integer(1))]
                                  + entries.map { $0.encoded(status: .notStarted) })
        try await nano.send(stream, topic: route, body: start)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(300)
        var manifestSent = false
        var completed = Set<String>()
        while clock.now < deadline {
            let message: NanoUdpSession.StreamEvent
            do {
                message = try await nano.receive(stream, timeout: min(.seconds(30), clock.now.duration(to: deadline))) { event in
                    if case let .message(topic, _) = event { return topic == route || topic == ack || topic == request }
                    return false
                }
            } catch where completed.count == entries.count && Phone.isUnconfirmedSend(error) {
                throw PhoneFileError.deliveryUnconfirmed
            }
            guard case let .message(topic, bytes) = message else { continue }
            let fields = try Proto.decode(bytes)
            if topic == route {
                guard string(fields, 1) == transferID else { continue }
                switch string(fields, 2) {
                case "FileTransferToPhoneFile" where !manifestSent:
                    try await nano.send(stream, topic: manifest, body: Proto.encode(entries.map(\.manifest)))
                    manifestSent = true
                case "FileTransferToPhoneCompleted":
                    guard fields.integer(4) == UInt64(entries.count), completed.count == entries.count else {
                        throw PhoneFileError.incomplete
                    }
                    return
                case "FileTransferToPhoneRejected": throw PhoneFileError.rejected(0)
                default: break
                }
            } else {
                let selected: Set<String>
                if topic == ack {
                    guard manifestSent, fields.integer(1) == 1 else { throw PhoneFileError.rejected(fields.integer(1) ?? 0) }
                    selected = Set(entries.map(\.id))
                } else {
                    selected = Set(try fields.compactMap { field -> String? in
                        guard field.number == 1, case let .bytes(data) = field.value,
                              let item = try Proto.decode(data).bytes(2) else { return nil }
                        return string(try Proto.decode(item), 1)
                    })
                }
                for (index, entry) in entries.enumerated() where selected.contains(entry.id) && !completed.contains(entry.id) {
                    try await sendBlob(entry, from: urls[index], over: nano, stream: stream, deadline: deadline)
                    do {
                        try await waitForBlobClose(entry, over: nano, stream: stream, deadline: deadline)
                    } catch where Phone.isUnconfirmedSend(error) {
                        throw PhoneFileError.deliveryUnconfirmed
                    }
                    completed.insert(entry.id)
                }
            }
        }
        throw completed.count == entries.count ? PhoneFileError.deliveryUnconfirmed : PhoneFileError.incomplete
    }

    private static func sendBlob(_ entry: Entry, from url: URL, over nano: NanoUdpSession,
                                 stream: NanoUdpSession.NamedStreams, deadline: ContinuousClock.Instant) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try await nano.send(stream, blob: .start(name: entry.id, size: entry.size))
        var remaining = entry.size
        var block: UInt64 = 0
        while remaining > 0 {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw PhoneFileError.incomplete }
            let blockSize = UInt32(min(100_000, remaining))
            var offset: UInt32 = 0
            while offset < blockSize {
                try Task.checkCancellation()
                let count = Int(min(1024, blockSize - offset))
                guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw PhoneFileError.incomplete }
                try await nano.send(stream, blob: .chunk(name: entry.id, size: entry.size, blockIndex: block,
                    blockSize: blockSize, offset: offset, transaction: (blockSize + 1023) / 1024, bytes: bytes))
                offset += UInt32(count)
                if offset % (16 * 1024) == 0 { try await Task.sleep(for: .milliseconds(2)) }
            }
            remaining -= UInt64(blockSize)
            block += 1
        }
        guard try file.read(upToCount: 1)?.isEmpty != false else { throw PhoneFileError.incomplete }
        try await nano.send(stream, blob: .close(name: entry.id, status: 1))
    }

    private static func waitForBlobClose(_ entry: Entry, over nano: NanoUdpSession, stream: NanoUdpSession.NamedStreams,
                                         deadline: ContinuousClock.Instant) async throws {
        while ContinuousClock.now < deadline {
            let event = try await nano.receive(stream, timeout: min(.seconds(30), ContinuousClock.now.duration(to: deadline))) { event in
                if case let .blob(packet) = event { return packet.name == entry.id }
                return false
            }
            if case let .blob(.close(_, status)) = event {
                guard status == 4 else { throw PhoneFileError.rejected(UInt64(status)) }
                return
            }
        }
        throw PhoneFileError.deliveryUnconfirmed
    }
}
