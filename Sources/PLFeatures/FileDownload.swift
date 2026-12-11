import Foundation
import CoreServices
import OSLog
import PLNano
import PLWire

private let downloadLog = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "FileDownload")

package enum FileDownload {
    package static let scenario = "fileTransfer_1EAA053C-0354-4DF8-AA05-888312CCC57E"
    private static let streamError = "/com.microsoft.mmx.agents.files.transport.files_stream_error"
    static let maxSize: UInt64 = 64 * 1024 * 1024

    package static func receive(name: String, streamID: String, size: UInt64, over nano: NanoUdpSession,
                        stream: NanoUdpSession.NamedStreams, directory: URL) async throws -> URL {
        for attempt in 1...3 {
            do {
                return try await receiveAttempt(name: name, streamID: streamID, size: size,
                                                over: nano, stream: stream, directory: directory)
            } catch PhoneFileError.incomplete where attempt < 3 {
                downloadLog.notice("Retrying incomplete file download after attempt \(attempt, privacy: .public)")
            }
        }
        throw PhoneFileError.incomplete
    }

    private static func receiveAttempt(name: String, streamID: String, size: UInt64, over nano: NanoUdpSession,
                                       stream: NanoUdpSession.NamedStreams, directory: URL) async throws -> URL {
        guard size > 0, size <= maxSize else { throw PhoneFileError.unsupportedSize }
        let basename = (name as NSString).lastPathComponent
        guard !basename.isEmpty, basename != ".", basename != "..", basename != "/", !basename.utf8.contains(0) else {
            throw WireError.malformed
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".PhoneLink-\(UUID().uuidString).partial")
        guard fm.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? fm.removeItem(at: temporary) }
        let file = try FileHandle(forUpdating: temporary)
        defer { try? file.close() }

        let key = Data(streamID.utf8)
        let manifestEntry = Proto.encode([.init(1, .bytes(key)), .init(2, .integer(size))])
        let entry = Proto.encode([.init(1, .bytes(key)), .init(2, .bytes(manifestEntry))])
        let trace = Proto.encode([.init(1, .bytes(Data(traceID(length: 32).utf8))),
                                  .init(2, .bytes(Data(traceID(length: 16).utf8))),
                                  .init(3, .bytes(Data(traceID(length: 32).utf8)))])
        let request = Proto.encode([.init(1, .bytes(entry)), .init(2, .bytes(trace))])
        let manifestAck = "/\(stream.scenario)/ManifestAck"
        try await nano.send(stream, topic: "/\(stream.scenario)/ManifestRequest", body: request)
        var started = false
        var nominalBlockSize: UInt64?
        var queued: [NanoBlob] = []
        var ranges: [Range<UInt64>] = []
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(300)
        while clock.now < deadline {
            let event = try await nano.receive(stream, timeout: min(.seconds(15), clock.now.duration(to: deadline))) { event in
                switch event {
                case let .blob(frame): frame.name == streamID
                case let .message(topic, _): topic == manifestAck || topic == streamError
                }
            }
            switch event {
            case let .message(topic, payload):
                let fields = try Proto.decode(payload)
                if topic == manifestAck, fields.integer(1) != 1 {
                    throw PhoneFileError.rejected(fields.integer(1) ?? 0)
                }
                if topic == streamError, fields.bytes(1) == key { throw PhoneFileError.rejected(fields.integer(2) ?? 0) }
            case let .blob(frame):
                switch frame {
                case let .start(_, advertised):
                    guard !started, size == advertised else { throw WireError.malformed }
                    started = true
                case let .chunk(_, advertised, block, blockSize, _, _, _):
                    guard started, advertised == size else { throw WireError.malformed }
                    if block == 0, nominalBlockSize == nil { nominalBlockSize = UInt64(blockSize) }
                    guard let nominalBlockSize else {
                        guard queued.count < 256 else { throw WireError.limitExceeded }
                        queued.append(frame)
                        continue
                    }
                    try apply(frame, nominalBlockSize: nominalBlockSize, size: size, file: file, ranges: &ranges)
                    if !queued.isEmpty {
                        for pending in queued {
                            try apply(pending, nominalBlockSize: nominalBlockSize, size: size, file: file, ranges: &ranges)
                        }
                        queued.removeAll()
                    }
                case let .close(_, status):
                    guard status == 1 else { throw PhoneFileError.rejected(UInt64(status)) }
                    do {
                        try await nano.send(stream, blob: .queue(name: streamID, depth: 1))
                        try await nano.send(stream, blob: .close(name: streamID, status: 4))
                        try await nano.send(stream, blob: .queue(name: streamID, depth: 0))
                    } catch NanoError.closed {
                        // The sender can close the channel as soon as its last data is delivered.
                    }
                    guard started, ranges == [0..<size] else {
                        let received = ranges.reduce(UInt64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
                        downloadLog.error("Blob closed before complete file coverage: expected=\(size, privacy: .public), received=\(received, privacy: .public), ranges=\(ranges.count, privacy: .public), started=\(started, privacy: .public)")
                        throw PhoneFileError.incomplete
                    }
                    try file.synchronize()
                    try Task.checkCancellation()
                    return try publish(temporary, basename: basename, directory: directory)
                case .queue: continue
                }
            }
        }
        throw PhoneFileError.incomplete
    }

    private static func apply(_ frame: NanoBlob, nominalBlockSize: UInt64, size: UInt64, file: FileHandle,
                              ranges: inout [Range<UInt64>]) throws {
        guard case let .chunk(_, _, block, blockSize, offset, _, bytes) = frame else { throw WireError.malformed }
        let (base, overflow) = block.multipliedReportingOverflow(by: nominalBlockSize)
        guard !overflow, base < size, blockSize == min(nominalBlockSize, size - base) else { throw WireError.malformed }
        let lower = base + UInt64(offset)
        guard lower <= size, UInt64(bytes.count) <= size - lower else { throw WireError.malformed }
        let upper = lower + UInt64(bytes.count)
        var first = 0
        var last = ranges.count
        while first < last {
            let middle = (first + last) / 2
            if ranges[middle].upperBound < lower { first = middle + 1 }
            else { last = middle }
        }
        let index = first
        var joined = lower..<upper
        if index < ranges.count, ranges[index].overlaps(joined) {
            guard ranges[index].lowerBound <= lower, upper <= ranges[index].upperBound else { throw WireError.malformed }
            try file.seek(toOffset: lower)
            guard try file.read(upToCount: bytes.count) == bytes else { throw WireError.malformed }
            return
        }
        if index < ranges.count, ranges[index].upperBound == lower {
            joined = ranges.remove(at: index).lowerBound..<upper
        }
        if index < ranges.count, ranges[index].lowerBound <= upper {
            guard ranges[index].lowerBound == upper else { throw WireError.malformed }
            joined = joined.lowerBound..<ranges.remove(at: index).upperBound
        }
        try file.seek(toOffset: lower)
        try file.write(contentsOf: bytes)
        ranges.insert(joined, at: index)
    }

    package static func saveBytes(_ data: Data, basename: String, directory: URL) throws -> URL {
        let clean = (basename as NSString).lastPathComponent
        guard !clean.isEmpty, clean != ".", clean != "..", clean != "/", !clean.utf8.contains(0) else {
            throw WireError.malformed
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".PhoneLink-\(UUID().uuidString).partial")
        defer { try? fm.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        return try publish(temporary, basename: clean, directory: directory)
    }

    package static func publish(_ temporary: URL, basename: String, directory: URL) throws -> URL {
        let stem = (basename as NSString).deletingPathExtension
        let ext = (basename as NSString).pathExtension
        let fm = FileManager.default
        let quarantine: [String: Any] = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
            kLSQuarantineAgentNameKey as String: "PhoneLinkMac"
        ]
        // Apply quarantine before publishing so every hard link carries the same protection.
        try (temporary as NSURL).setResourceValue(quarantine, forKey: .quarantinePropertiesKey)
        for attempt in 0..<1000 {
            let suffix = ext.isEmpty ? "" : "." + ext
            let name = attempt == 0 ? basename : "\(stem) (\(attempt))\(suffix)"
            let destination = directory.appendingPathComponent(name)
            do {
                try fm.linkItem(at: temporary, to: destination)
                return destination
            } catch {
                guard fm.fileExists(atPath: destination.path) else { throw error }
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func traceID(length: Int) -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(length))
    }
}
