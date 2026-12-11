import Darwin
import Dispatch
import Foundation
import OSLog
import PLWire

public struct NanoSetup: Sendable {
    let key: Data
    let salt: Data
    let hosts: [String]
    let port: UInt16

    public init(_ data: Data, allowLoopback: Bool = true) throws {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let security = json["security"] as? [String: Any],
              let key = Self.hex(security["key"], count: 16),
              let salt = Self.hex(security["salt"], count: 14),
              let rawPort = json["port"], let port = UInt16(String(describing: rawPort)), port > 0,
              let interfaces = json["ip"] as? [String: Any] else { throw WireError.malformed }
        var hosts: [String] = []
        for index in interfaces.keys.compactMap(Int.init).sorted() {
            guard let item = interfaces[String(index)] as? [String: Any],
                  let host = item["addr"] as? String, !host.utf8.contains(0),
                  NanoEndpoint(host: host, port: port) != nil,
                  host != "0.0.0.0", let firstOctet = host.split(separator: ".").first.flatMap({ UInt8($0) }),
                  firstOctet < 224, allowLoopback || firstOctet != 127,
                  !hosts.contains(host) else { continue }
            hosts.append(host)
        }
        guard !hosts.isEmpty, hosts.count <= 32 else { throw WireError.malformed }
        self.key = key
        self.salt = salt
        self.hosts = hosts
        self.port = port
    }

    private static func hex(_ value: Any?, count: Int) -> Data? {
        guard let string = value as? String, string.utf8.count == count * 2 else { return nil }
        let bytes = Array(string.utf8)
        let result = stride(from: 0, to: bytes.count, by: 2).compactMap { index in
            UInt8(String(decoding: bytes[index..<index+2], as: UTF8.self), radix: 16)
        }
        return result.count == count ? Data(result) : nil
    }
}

public enum NanoError: Error, LocalizedError, Sendable {
    case closed, timedOut(String), rejected(String), socket(Int32)
    case channelValidation(availability: UInt64, version: UInt64)

    public var errorDescription: String? {
        switch self {
        case .closed:
            PLL10n.string("error.nano.closed", fallback: "Direct connection to your phone was closed.")
        case .timedOut:
            PLL10n.string("error.nano.timedOut", fallback: "Your phone did not respond to the direct connection.")
        case .rejected:
            PLL10n.string("error.nano.rejected", fallback: "Your phone rejected the direct connection request.")
        case .channelValidation(4, _):
            PLL10n.string("error.nano.untrustedDevice", fallback: "Your phone could not verify this Mac as a trusted device.")
        case .channelValidation:
            PLL10n.string("error.nano.channelValidation", fallback: "Your phone did not approve the direct connection.")
        case .socket:
            PLL10n.string("error.nano.socket", fallback: "Could not open a direct connection due to a network issue.")
        }
    }
}

private struct NanoEndpoint: Equatable, Sendable {
    let address: UInt32
    let port: UInt16

    init?(host: String, port: UInt16) {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        self.address = address.s_addr
        self.port = port.bigEndian
    }

    init(_ socketAddress: sockaddr_in) {
        address = socketAddress.sin_addr.s_addr
        port = socketAddress.sin_port
    }

    var socketAddress: sockaddr_in {
        var result = sockaddr_in()
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        result.sin_family = sa_family_t(AF_INET)
        result.sin_port = port
        result.sin_addr.s_addr = address
        return result
    }
}

public actor NanoUdpSession {
    public typealias Handler = @Sendable (DCGMessage) async throws -> Data?
    private static let createTopic = "/Channel/ProtoCreatePlatformChannelRequest"
    private static let resultTopic = "/Channel/ProtoPeerPlatformChannelCreationResult"
    private static let validationTopic = "/InternalMessaging/ChannelValidation"
    private static let internalMessaging = "internalMessaging_F52ED1B1-E828-4C13-A61F-75E48526424F"
    private static let fragmentTopic = "/InternalMessaging/com.microsoft.mmx.agents.ypp.nano.transport.fragment"
    private static let ackTopic = "/InternalMessaging/com.microsoft.mmx.agents.ypp.nano.transport.ack"
    private static let fragmentLimit = 16_384
    private let log = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Nano")

    private struct Channel {
        var created: String?
        var opened: String?
        var isBlob = false
        var consumer: String?
        var receivedVersion = false
        var isReady = false
    }

    private struct Assembly {
        let count: Int
        let length: Int
        let tag: Int
        var deadline: ContinuousClock.Instant
        var pieces: [Int: Data] = [:]
        var bytes = 0
    }

    private struct MuxKey: Hashable { let channel: UInt32; let transaction: UInt32 }
    private struct DCGKey: Hashable { let session: String; let id: UInt64 }
    private struct FrameKey: Hashable { let channel: UInt32; let transaction: UInt32; let offset: Int }
    private struct StreamOpen {
        let scenario: String
        var approved = false
        var messaging: UInt32?
        var blob: UInt32?
    }

    public struct NamedStreams: Sendable {
        public let scenario: String
        fileprivate let messaging: UInt32
        fileprivate let blob: UInt32
        fileprivate let consumer: String
    }

    public enum StreamEvent: Sendable {
        case message(topic: String, body: Data)
        case blob(NanoBlob)
    }

    private struct StreamRequest {
        let scenario: String
        let consumer: String
    }

    private struct Topic {
        let channel: UInt32
        let name: String
        let body: Data
    }

    private let protection: NanoProtection
    private let candidates: [NanoEndpoint]
    private let clock = ContinuousClock()
    private let startedAt = ContinuousClock.now
    private let sessionID = UUID().uuidString
    private var selected: NanoEndpoint?
    private var socket: Int32?
    private var source: (any DispatchSourceRead)?
    private var reader: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var lastInbound = ContinuousClock.now
    private var nextProbe = ContinuousClock.now
    private var heartbeatInterval = Duration.milliseconds(400)
    private var silenceTimeout = Duration.seconds(30)
    private var nextHeartbeat: ContinuousClock.Instant?
    private var heartbeatCadence: UInt32 = 10
    private var heartbeatCount: UInt64 = 0
    private var remoteBodyMax = 0
    private var rateHandshake = false
    private var rtpSequence: UInt32 = 0x4000
    private var sendSequence: UInt16 = 0xdf
    private var remoteSequence: UInt16 = 0
    private var lastPeerTransportAck: UInt16?
    private var invalidFrames = 0
    private var counters: [UInt32: UInt16] = [:]
    private var transaction: UInt32 = 0
    private var messageID: UInt64 = 0
    private var dcgSequence: UInt64 = 100
    private var channels: [UInt32: Channel] = [:]
    private var topics: [Topic] = []
    private var streamOpens: [String: StreamOpen] = [:]
    private var streamRequests: [StreamRequest] = []
    private var streamEvents: [String: [StreamEvent]] = [:]
    private var blobSeen: [UInt32: Set<UInt16>] = [:]
    private var blobHistory: [UInt32: [UInt16]] = [:]
    private var closedChannels = Set<UInt32>()
    private var mux: [MuxKey: Assembly] = [:]
    private var finishedMux = Set<MuxKey>()
    private var muxHistory: [MuxKey] = []
    private var dcg: [DCGKey: Assembly] = [:]
    private var seenFrames = Set<FrameKey>()
    private var frameHistory: [FrameKey] = []
    private var completed = Set<DCGKey>()
    private var completedHistory: [DCGKey] = []
    private var handlers: [String: Handler] = [:]
    private var responseAcknowledged: (@Sendable (DCGMessage, Data) async -> Void)?
    private var outstandingAcks = Set<UInt64>()
    private var acks: [UInt64: Bool] = [:]
    private var outstandingResponses = Set<String>()
    private var responses: [String: DCGMessage] = [:]
    private var ready = false
    private var allowResponsesAfterClose = true

    public init(setup: NanoSetup) throws {
        protection = try NanoProtection(masterKey: setup.key, masterSalt: setup.salt)
        candidates = setup.hosts.compactMap { NanoEndpoint(host: $0, port: setup.port) }
    }

    public var isReady: Bool { ready && socket != nil }

    public func handle(_ route: String, handler: @escaping Handler) {
        handlers[route] = handler
    }

    public func onResponseAcknowledged(_ handler: @escaping @Sendable (DCGMessage, Data) async -> Void) {
        responseAcknowledged = handler
    }

    public func connect() async throws {
        guard socket == nil else { throw NanoError.rejected("already started") }
        try openSocket()
        do {
            try await acceptChannel(0, scenario: "DeviceConnection")
            let consumer = UUID().uuidString
            let request = Proto.encode([.init(1, .integer(3)),
                                        .init(2, .bytes(Data(Self.internalMessaging.utf8))),
                                        .init(3, .bytes(Data(consumer.utf8)))])
            let createFrame = try topicFrame(0, Self.createTopic, request)
            let retry = retryStartup(0, frame: createFrame)
            defer { retry.cancel() }
            try sendChannel(0, 35, createFrame)
            try await acceptChannel(1, scenario: Self.internalMessaging, consumer: consumer)
            let result = try Proto.decode(try await nextTopic(0, Self.resultTopic, stage: "InternalMessaging create result"))
            retry.cancel()
            guard result.integer(1) == 3, result.integer(3) == 1,
                  result.bytes(6) == Data(consumer.utf8) else { throw NanoError.rejected("channel result") }
            let traceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let spanID = String(traceID.prefix(16))
            let traceContext = Proto.encode([
                .init(1, .bytes(Data(traceID.utf8))),
                .init(2, .bytes(Data(spanID.utf8))),
                .init(3, .bytes(Data(traceID.utf8)))
            ])
            let payload = Proto.encode([.init(1, .bytes(traceContext)), .init(2, .integer(1)),
                                        .init(5, .integer(1)), .init(6, .integer(1))])
            let validationFrame = try topicFrame(1, Self.validationTopic, payload)
            let validationRetry = retryStartup(1, frame: validationFrame)
            defer { validationRetry.cancel() }
            try sendChannel(1, 35, validationFrame)
            let validation: [Proto.Field]
            do {
                validation = try Proto.decode(try await nextTopic(1, Self.validationTopic, stage: "InternalMessaging validation reply"))
            } catch NanoError.timedOut {
                let quiet = lastInbound.duration(to: clock.now) >= .seconds(2)
                let ack = lastPeerTransportAck.map(String.init) ?? "none"
                log.log("Validation timeout: last transport ACK \(ack, privacy: .public), next local sequence \(self.sendSequence, privacy: .public), peer quiet \(quiet, privacy: .public)")
                throw NanoError.timedOut("InternalMessaging validation reply")
            }
            let availability = validation.integer(3) ?? 0
            let version = validation.integer(4) ?? 0
            guard availability == 1, version >= 7 else {
                log.log("Channel validation rejected: availability \(availability, privacy: .public), version \(version, privacy: .public)")
                throw NanoError.channelValidation(availability: availability, version: version)
            }
            ready = true
            nextHeartbeat = clock.now + heartbeatInterval
        } catch {
            close()
            throw error
        }
    }

    public func close(allowLateRelayResponses: Bool = false) {
        allowResponsesAfterClose = allowLateRelayResponses
        guard socket != nil else { return }
        socket = nil
        ready = false
        reader?.cancel()
        timer?.cancel()
        source?.cancel()
        reader = nil
        timer = nil
        source = nil
        channels.removeAll()
        streamOpens.removeAll()
        streamRequests.removeAll()
        streamEvents.removeAll()
        blobSeen.removeAll()
        blobHistory.removeAll()
        closedChannels.removeAll()
        topics.removeAll()
        mux.removeAll()
        finishedMux.removeAll()
        muxHistory.removeAll()
        dcg.removeAll()
    }

    private func openSocket() throws {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw NanoError.socket(errno) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw NanoError.socket(code)
        }
        var bufferSize: Int32 = 4 * 1024 * 1024
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw NanoError.socket(code)
        }
        socket = fd
        lastInbound = clock.now
        nextProbe = clock.now
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        source.setEventHandler { continuation.yield(()) }
        source.setCancelHandler { continuation.finish(); Darwin.close(fd) }
        self.source = source
        reader = Task { [weak self] in
            for await _ in events {
                await self?.readSocket(fd)
            }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.tick()
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
        source.activate()
    }

    private func tick() {
        guard socket != nil else { return }
        let now = clock.now
        do {
            if selected == nil, now >= nextProbe {
                nextProbe = now + .milliseconds(500)
                let probe = Data([1, 0, 1, 0]) + Data(repeating: 0, count: 1436)
                try sendPacket(102, probe, tolerateUnreachable: true)
            }
            if let heartbeat = nextHeartbeat, now >= heartbeat {
                guard now - lastInbound <= silenceTimeout else { close(allowLateRelayResponses: ready); return }
                nextHeartbeat = now + heartbeatInterval
                heartbeatCount += 1
                let padded = heartbeatCount % UInt64(heartbeatCadence) == 0
                var bytes = fixedBytes(UInt32(max(0, min(remoteBodyMax, 1370) - 2)))
                bytes += Data(repeating: 0, count: 4)
                if padded { bytes += Data((0..<1362).map { _ in UInt8.random(in: .min ... .max) }) }
                else { bytes += Data([0, 0]) }
                try sendPacket(101, bytes)
            }
            mux = mux.filter { $0.value.deadline > now }
            dcg = dcg.filter { $0.value.deadline > now }
        } catch {
            close(allowLateRelayResponses: ready)
        }
    }

    private func readSocket(_ fd: Int32) {
        guard socket == fd else { return }
        var buffer = [UInt8](repeating: 0, count: 65536)
        for _ in 0..<128 {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = buffer.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, bytes.baseAddress, bytes.count, 0, $0, &length)
                    }
                }
            }
            if count < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { close(allowLateRelayResponses: ready) }
                return
            }
            let endpoint = NanoEndpoint(from)
            guard count > 0, selected.map({ $0 == endpoint }) ?? candidates.contains(where: { $0.address == endpoint.address }),
                  let (header, body) = try? protection.open(Data(buffer.prefix(count))) else { continue }
            selected = endpoint
            lastInbound = clock.now
            do { try receivePacket(header, body: body) }
            catch {
                log.error("Nano receive failed: \(String(describing: error), privacy: .public)")
                close(allowLateRelayResponses: ready)
                return
            }
        }
    }

    private func sendPacket(_ type: UInt8, _ body: Data, ssrc: UInt32 = 0, tolerateUnreachable: Bool = false) throws {
        guard let socket else { throw NanoError.closed }
        guard let sequence = UInt16(exactly: rtpSequence) else {
            close(allowLateRelayResponses: ready)
            throw NanoError.closed
        }
        rtpSequence += 1
        let header = Data([0x80, type]) + fixedBytes(sequence, littleEndian: false)
            + fixedBytes(UInt32(0)) + fixedBytes(ssrc, littleEndian: false)
        let packet = try protection.seal(header: header, body: body)
        var failure: Int32?
        var sent = false
        for target in selected.map({ [$0] }) ?? candidates {
            var address = target.socketAddress
            let count = packet.withUnsafeBytes { bytes in
                withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(socket, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if count == packet.count { sent = true }
            else if !tolerateUnreachable || ![EHOSTUNREACH, ENETUNREACH, EADDRNOTAVAIL].contains(errno) { failure = errno }
        }
        if !sent, let failure { throw NanoError.socket(failure) }
    }

    private func urcp(_ flags: UInt8) -> Data {
        let elapsed = startedAt.duration(to: clock.now).components
        let millis = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        return Data([flags, 0xd0]) + fixedBytes(remoteSequence) + fixedBytes(UInt32(truncatingIfNeeded: millis)) + Data([0])
    }

    private func acknowledge(_ sequence: UInt16) throws {
        remoteSequence = sequence
        try sendPacket(35, urcp(1) + Data([0, 0]))
    }

    private func sendChannel(_ channel: UInt32, _ type: UInt8, _ frame: Data) throws {
        let sequence = sendSequence
        let body = urcp(5) + fixedBytes(sequence) + frame
        sendSequence &+= 1
        try sendPacket(type, body, ssrc: 0x400 + channel)
    }

    private func receivePacket(_ header: Data, body: Data) throws {
        let type = header[1] & 0x7f
        var rtp = ByteReader(Data(header.dropFirst(8)))
        let ssrc = try rtp.fixed(UInt32.self, littleEndian: false)
        if type != 102 { remoteBodyMax = max(remoteBodyMax, body.count) }
        if ssrc == 0 {
            switch (type, body.count) {
            case (35, 4...) where body[1] == 0xd0 && body[0] == 1:
                var ack = ByteReader(Data(body.dropFirst(2)))
                lastPeerTransportAck = try ack.fixed(UInt16.self)
            case (102, 7...):
                if body.starts(with: [1, 0]) { try sendPacket(102, Data([2, 0]) + fixedBytes(UInt32(body.count - 2))) }
            case (101, 42):
                readHeartbeat(body)
                try sendPacket(100, Data([0, 0, 3, 0, 14, 100, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0]))
                try sendPacket(101, Data([40, 0, 0, 0, 18, 0, 0, 0, 0, 0]))
                rateHandshake = true
            case (100, 19) where rateHandshake:
                try sendPacket(100, Data([1, 0, 225, 0, 0, 0, 0, 0, 0, 0]))
            case (104, _):
                if let hdr = try? URCPHeader.decode(body) { try acknowledge(hdr.sequence) }
            default: break
            }
            return
        }
        guard ssrc >= 0x400, type == 35 || type == 97 else { return }
        let channel = ssrc - 0x400
        let hdr: URCPHeader
        do { hdr = try URCPHeader.decode(body) }
        catch {
            log.error("Nano invalid URCP header (PT \(type, privacy: .public), channel \(channel, privacy: .public), \(body.count, privacy: .public) bytes)")
            throw error
        }
        let frame = Data(body.dropFirst(hdr.length))
        try acknowledge(hdr.sequence)
        do {
            if type == 97 { try receiveControl(channel, frame) }
            else { try receiveFrame(channel, frame) }
            invalidFrames = 0
        } catch WireError.malformed where type == 35 && channels[channel]?.isBlob != true {
            // One undecodable frame should not end the session: the DCG layer resends a piece whose
            // ACK never arrives. Log framing metadata to diagnose layouts the parser misreads.
            invalidFrames += 1
            log.error("Nano dropped invalid frame (channel \(channel, privacy: .public), \(frame.count, privacy: .public) bytes, URCP length \(hdr.length, privacy: .public), run \(self.invalidFrames, privacy: .public))")
            if invalidFrames >= 16 { throw WireError.malformed }
        } catch {
            let isBlob = channels[channel]?.isBlob == true
            log.error("Nano invalid frame (PT \(type, privacy: .public), channel \(channel, privacy: .public), Blob \(isBlob, privacy: .public), \(frame.count, privacy: .public) bytes)")
            throw error
        }
    }

    private func readHeartbeat(_ body: Data) {
        var reader = ByteReader(Data(body.dropFirst(4)))
        guard let flags = try? reader.fixed(UInt32.self), flags == 9,
              let interval = try? reader.fixed(UInt64.self), (50...10_000).contains(interval),
              let timeout = try? reader.fixed(UInt64.self), (1_000...600_000).contains(timeout),
              let cadence = try? reader.fixed(UInt32.self), (1...1000).contains(cadence) else { return }
        heartbeatInterval = .milliseconds(Int(interval))
        silenceTimeout = .milliseconds(max(45_000, Int(timeout)))
        heartbeatCadence = cadence
    }

    private func receiveControl(_ channel: UInt32, _ data: Data) throws {
        var reader = ByteReader(data)
        let type = try reader.fixed(UInt32.self)
        if type == 4, data.count == 10, data.dropFirst(4).allSatisfy({ $0 == 0 }) {
            if channel <= 1 { throw NanoError.closed }
            if channels[channel] != nil, closedChannels.insert(channel).inserted {
                try sendChannel(channel, 97, Self.channelClose)
            }
            return
        }
        let first: String?
        switch type {
        case 2:
            first = try reader.text(Int(reader.fixed(UInt16.self)))
            guard try reader.fixed(UInt32.self) == 0 else { throw WireError.malformed }
        case 3: first = nil
        default: throw WireError.malformed
        }
        let descriptor = try reader.text(Int(reader.fixed(UInt32.self)))
        let trailer = try reader.take(10)
        let isBlob = trailer == Self.blobTrailer
        guard first == nil || first == descriptor, !descriptor.utf8.contains(0),
              (trailer == Self.controlTrailer || isBlob), reader.remaining == 0 else { throw WireError.malformed }
        if channel <= 1 {
            guard !isBlob else { throw WireError.malformed }
            if type == 2 { channels[channel, default: Channel()].created = descriptor }
            else { channels[channel, default: Channel()].opened = descriptor }
            return
        }
        let parts = descriptor.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
        let className = isBlob ? "Blob" : "Messaging"
        guard parts.count == 4, parts[0] == "Microsoft::Basix::Dct::Channel::Class::" + className,
              UInt32(parts[1]) == channel, parts[2] == (isBlob ? "5" : "4"),
              let properties = URLComponents(string: "?" + parts[3])?.queryItems,
              let consumer = properties.first(where: { $0.name == "ConsumerId" })?.value,
              var opening = streamOpens[consumer],
              properties.contains(where: { $0.name == "ScenarioId" && $0.value == opening.scenario }) else { return }
        var state = channels[channel] ?? Channel(isBlob: isBlob, consumer: consumer)
        guard state.consumer == consumer, state.isBlob == isBlob else { throw WireError.malformed }
        if type == 2 { state.created = descriptor }
        else { state.opened = descriptor }
        if !state.isReady, let created = state.created, created == state.opened {
            let existing = isBlob ? opening.blob : opening.messaging
            guard existing == nil || existing == channel else { throw WireError.malformed }
            try sendChannel(channel, 97, fixedBytes(UInt32(3)) + fixedBytes(UInt32(0)) + trailer)
            try sendChannel(channel, 35, isBlob ? NanoBlob.handshake : MuxMessageFrame.handshakeBytes)
            state.isReady = true
            if isBlob { opening.blob = channel }
            else { opening.messaging = channel }
            streamOpens[consumer] = opening
        }
        channels[channel] = state
    }

    private static let controlTrailer = Data([0, 0, 0, 0, 0, 0, 0xf0, 0x3f, 0, 0])
    private static let blobTrailer = Data([0, 0, 0, 0, 0, 0, 0xe0, 0x3f, 0, 0])
    private static let channelClose = Data([4, 0, 0, 0, 0, 0, 0, 0, 0, 0])

    private func acceptChannel(_ channel: UInt32, scenario: String, consumer: String? = nil) async throws {
        let descriptor = try await wait(.seconds(10), stage: "channel \(channel) open") {
            guard let state = channels[channel], let create = state.created, create == state.opened else { return nil as String? }
            return create
        }
        let parts = descriptor.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4,
              let properties = URLComponents(string: "?" + parts[3])?.queryItems,
              properties.contains(where: { $0.name == "ScenarioId" && $0.value == scenario }),
              consumer == nil || properties.contains(where: { $0.name == "ConsumerId" && $0.value == consumer }) else {
            throw NanoError.rejected("channel descriptor")
        }
        try sendChannel(channel, 97, fixedBytes(UInt32(3)) + fixedBytes(UInt32(0)) + Self.controlTrailer)
        try sendChannel(channel, 35, MuxMessageFrame.handshakeBytes)
        _ = try await wait(.seconds(8), stage: "channel \(channel) version") {
            channels[channel]?.receivedVersion == true ? true : nil
        }
        channels[channel]?.isReady = true
    }

    private func nextTopic(_ channel: UInt32, _ name: String, stage: String) async throws -> Data {
        try await wait(.seconds(10), stage: stage) {
            guard let index = topics.firstIndex(where: { $0.channel == channel && $0.name == name }) else { return nil }
            return topics.remove(at: index).body
        }
    }

    private func retryStartup(_ channel: UInt32, frame: Data) -> Task<Void, Never> {
        Task { [weak self] in
            for _ in 0..<2 {
                do {
                    try await Task.sleep(for: .milliseconds(750))
                    try await self?.sendChannel(channel, 35, frame)
                } catch { return }
            }
        }
    }

    private func topicFrame(_ channel: UInt32, _ topic: String, _ body: Data) throws -> Data {
        let counter = counters[channel, default: 0]
        let frame = try MuxMessageFrame.encode(counter: counter, transaction: transaction &+ 1, topic: topic, body: body)
        transaction &+= 1
        counters[channel] = counter &+ 1
        return frame
    }

    private func sendTopic(_ channel: UInt32, _ topic: String, _ body: Data) throws {
        try sendChannel(channel, 35, topicFrame(channel, topic, body))
    }

    private func receiveFrame(_ channel: UInt32, _ data: Data) throws {
        guard channel <= 1 || channels[channel] != nil && !closedChannels.contains(channel) else { return }
        if let state = channels[channel], state.isBlob, let consumer = state.consumer {
            if data == NanoBlob.handshake {
                channels[channel]?.receivedVersion = true
                return
            }
            let (counter, frame) = try NanoBlob.decode(data)
            guard state.receivedVersion, blobSeen[channel, default: []].insert(counter).inserted else { return }
            blobHistory[channel, default: []].append(counter)
            if blobHistory[channel, default: []].count > 512, let old = blobHistory[channel]?.removeFirst() {
                blobSeen[channel]?.remove(old)
            }
            try enqueue(.blob(frame), for: consumer)
            return
        }
        switch try MuxMessageFrame.decode(data) {
        case .handshake:
            channels[channel, default: Channel()].receivedVersion = true
        case let .chunk(chunk):
            let assembled: Data
            if chunk.count == 1 {
                let frame = FrameKey(channel: channel, transaction: chunk.transaction, offset: chunk.offset)
                guard seenFrames.insert(frame).inserted else { return }
                frameHistory.append(frame)
                if frameHistory.count > 512 { seenFrames.remove(frameHistory.removeFirst()) }
                assembled = chunk.data
            } else {
                guard let data = try assembleMux(chunk, on: channel) else { return }
                assembled = data
            }
            guard let name = String(data: assembled.prefix(chunk.topicLength), encoding: .utf8) else { throw WireError.malformed }
            let body = Data(assembled.dropFirst(chunk.topicLength))
            if channel == 1, name == Self.fragmentTopic || name == Self.ackTopic {
                try receiveDCG(name, body)
            } else if channel == 0, name == Self.createTopic {
                try receiveStreamRequest(body)
            } else if channel == 0, name == Self.resultTopic, try receiveStreamResult(body) {
                return
            } else if (channel == 0 && name == Self.resultTopic) || (channel == 1 && name == Self.validationTopic) {
                guard topics.count < 64 else { throw WireError.limitExceeded }
                topics.append(Topic(channel: channel, name: name, body: body))
            } else if let state = channels[channel], state.receivedVersion, let consumer = state.consumer {
                try enqueue(.message(topic: name, body: body), for: consumer)
            }
        }
    }

    private func assembleMux(_ chunk: MuxMessageChunk, on channel: UInt32) throws -> Data? {
        let key = MuxKey(channel: channel, transaction: chunk.transaction)
        guard !finishedMux.contains(key) else { return nil }
        guard mux[key] != nil || mux.count < 16 else { throw WireError.limitExceeded }
        var assembly = mux.removeValue(forKey: key) ?? Assembly(count: chunk.count, length: chunk.totalLength,
            tag: chunk.topicLength, deadline: clock.now + .seconds(90))
        guard assembly.count == chunk.count, assembly.length == chunk.totalLength,
              assembly.tag == chunk.topicLength else { throw WireError.malformed }
        if let previous = assembly.pieces[chunk.offset] {
            guard previous == chunk.data else { throw WireError.malformed }
            mux[key] = assembly
            return nil
        }
        guard assembly.bytes <= assembly.length - chunk.data.count,
              mux.values.reduce(assembly.bytes, { $0 + $1.bytes }) <= 2 * wireLimit - chunk.data.count else {
            throw WireError.limitExceeded
        }
        assembly.pieces[chunk.offset] = chunk.data
        assembly.bytes += chunk.data.count
        assembly.deadline = clock.now + .seconds(90)
        if assembly.pieces.count == assembly.count {
            guard let result = joinedMux(assembly.pieces, length: assembly.length) else { throw WireError.malformed }
            finishMux(key)
            return result
        }

        // S25+ can restart a stalled response with a new transaction ID. Only join attempts
        // if their layouts agree and a chunk received for both IDs matches byte for byte.
        for (otherKey, other) in mux where otherKey.channel == channel && other.count == assembly.count
            && other.length == assembly.length && other.tag == assembly.tag
            && other.pieces.count + assembly.pieces.count > assembly.count {
            let common = other.pieces.filter { assembly.pieces[$0.key] != nil }
            guard !common.isEmpty, common.allSatisfy({ assembly.pieces[$0.key] == $0.value }) else { continue }
            let joined = assembly.pieces.merging(other.pieces) { own, _ in own }
            if joined.count == assembly.count, let result = joinedMux(joined, length: assembly.length) {
                mux[otherKey] = nil
                finishMux(key)
                finishMux(otherKey)
                return result
            }
        }
        mux[key] = assembly
        return nil
    }

    private func joinedMux(_ pieces: [Int: Data], length: Int) -> Data? {
        var complete = Data(capacity: length)
        for offset in pieces.keys.sorted() {
            guard offset == complete.count, let bytes = pieces[offset] else { return nil }
            complete += bytes
        }
        return complete.count == length ? complete : nil
    }

    private func finishMux(_ key: MuxKey) {
        finishedMux.insert(key)
        muxHistory.append(key)
        if muxHistory.count > 256 { finishedMux.remove(muxHistory.removeFirst()) }
    }

    public func openNamedStreams(_ scenario: String) async throws -> NamedStreams {
        let consumer = UUID().uuidString
        try registerStream(scenario, consumer: consumer, approved: false)
        do {
            let request = Proto.encode([.init(1, .integer(1)), .init(2, .bytes(Data(scenario.utf8))),
                                        .init(3, .bytes(Data(consumer.utf8)))])
            let frame = try topicFrame(0, Self.createTopic, request)
            let retry = retryStartup(0, frame: frame)
            defer { retry.cancel() }
            try sendChannel(0, 35, frame)
            return try await readyStream(consumer)
        } catch {
            closeStream(consumer)
            throw error
        }
    }

    public func acceptNamedStreams(_ scenario: String) async throws -> NamedStreams {
        let pending = try await wait(.seconds(10), stage: "incoming NamedStreams") {
            guard let index = streamRequests.firstIndex(where: { $0.scenario == scenario }) else { return nil as StreamRequest? }
            return streamRequests.remove(at: index)
        }
        try registerStream(scenario, consumer: pending.consumer, approved: true)
        do {
            let response = Proto.encode([.init(1, .integer(1)), .init(2, .bytes(Data(scenario.utf8))),
                                         .init(3, .integer(1)), .init(6, .bytes(Data(pending.consumer.utf8)))])
            try sendTopic(0, Self.resultTopic, response)
            return try await readyStream(pending.consumer)
        } catch {
            closeStream(pending.consumer)
            throw error
        }
    }

    private func validStreamName(_ name: String) -> Bool {
        let characters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.{}-".utf8
        return (1...128).contains(name.utf8.count) && name.utf8.allSatisfy { characters.contains($0) }
    }

    private func registerStream(_ scenario: String, consumer: String, approved: Bool) throws {
        guard isReady else { throw NanoError.closed }
        guard validStreamName(scenario), validStreamName(consumer),
              streamOpens[consumer] == nil, streamOpens.count < 8 else { throw WireError.limitExceeded }
        streamOpens[consumer] = StreamOpen(scenario: scenario, approved: approved)
    }

    private func readyStream(_ consumer: String) async throws -> NamedStreams {
        try await wait(.seconds(10), stage: "NamedStreams channels") {
            guard let open = streamOpens[consumer] else { throw NanoError.rejected("NamedStreams") }
            guard open.approved, let messaging = open.messaging, let blob = open.blob,
                  channels[messaging]?.receivedVersion == true,
                  channels[blob]?.receivedVersion == true else { return nil }
            log.log("Nano NamedStreams channels ready")
            return NamedStreams(scenario: open.scenario, messaging: messaging, blob: blob, consumer: consumer)
        }
    }

    private func receiveStreamRequest(_ body: Data) throws {
        let fields = try Proto.decode(body)
        guard fields.integer(1) == 1,
              let scenario = fields.bytes(2).flatMap({ String(data: $0, encoding: .utf8) }), validStreamName(scenario),
              let consumer = fields.bytes(3).flatMap({ String(data: $0, encoding: .utf8) }), validStreamName(consumer),
              streamOpens[consumer] == nil, !streamRequests.contains(where: { $0.consumer == consumer }),
              streamRequests.count < 8 else { return }
        streamRequests.append(StreamRequest(scenario: scenario, consumer: consumer))
    }

    private func receiveStreamResult(_ body: Data) throws -> Bool {
        let fields = try Proto.decode(body)
        guard fields.integer(1) != 3 else { return false }
        let scenario = fields.bytes(2).flatMap { String(data: $0, encoding: .utf8) }
        let status = fields.integer(3)
        let matching = streamOpens.filter { $0.value.scenario == scenario && !$0.value.approved }
        let consumer = fields.bytes(6).flatMap { String(data: $0, encoding: .utf8) }
            ?? (status != 1 && matching.count == 1 ? matching.first?.key : nil)
        guard let consumer, let open = streamOpens[consumer] else { return true }
        if fields.integer(1) == 1, status == 1, scenario == open.scenario {
            streamOpens[consumer]?.approved = true
        } else { closeStream(consumer) }
        return true
    }

    public func close(_ stream: NamedStreams) {
        closeStream(stream.consumer)
    }

    private func closeStream(_ consumer: String) {
        streamOpens[consumer] = nil
        streamEvents[consumer] = nil
        for channel in channels.filter({ $0.value.consumer == consumer }).keys {
            if closedChannels.remove(channel) == nil {
                try? sendChannel(channel, 97, Self.channelClose)
            }
            channels[channel] = nil
            counters[channel] = nil
            blobSeen[channel] = nil
            blobHistory[channel] = nil
        }
    }

    private func enqueue(_ event: StreamEvent, for consumer: String) throws {
        guard streamOpens[consumer] != nil else { return }
        guard streamEvents[consumer, default: []].count < 1024 else {
            closeStream(consumer)
            return
        }
        streamEvents[consumer, default: []].append(event)
    }

    public func receive(_ stream: NamedStreams, timeout: Duration = .seconds(30),
                        matching: @Sendable (StreamEvent) -> Bool = { _ in true }) async throws -> StreamEvent {
        try await wait(timeout, stage: "NamedStreams receive") {
            if let index = streamEvents[stream.consumer]?.firstIndex(where: matching) {
                return streamEvents[stream.consumer]?.remove(at: index)
            }
            guard streamOpens[stream.consumer] != nil,
                  !closedChannels.contains(stream.blob), !closedChannels.contains(stream.messaging) else {
                throw NanoError.closed
            }
            return nil
        }
    }

    public func send(_ stream: NamedStreams, topic: String, body: Data) throws {
        guard streamOpens[stream.consumer] != nil, !closedChannels.contains(stream.messaging) else { throw NanoError.closed }
        try sendTopic(stream.messaging, topic, body)
    }

    public func send(_ stream: NamedStreams, blob: NanoBlob) throws {
        guard streamOpens[stream.consumer] != nil, !closedChannels.contains(stream.blob) else { throw NanoError.closed }
        let counter = counters[stream.blob, default: 0]
        let frame = try blob.encode(counter: counter)
        counters[stream.blob] = counter &+ 1
        try sendChannel(stream.blob, 35, frame)
    }

    private func base(_ type: UInt64, session: String) -> Proto.Field {
        .init(1, .bytes(Proto.encode([.init(1, .fixed64(1.0.bitPattern)),
                                     .init(2, .integer(type)), .init(3, .bytes(Data(session.utf8)))])))
    }

    private func receiveDCG(_ topic: String, _ body: Data) throws {
        let fields = try Proto.decode(body)
        guard let envelope = fields.bytes(1), let sequence = fields.integer(2) else { throw WireError.malformed }
        let metadata = try Proto.decode(envelope)
        guard let rawSession = metadata.bytes(3), !rawSession.isEmpty, rawSession.count <= 128,
              let session = String(data: rawSession, encoding: .utf8) else { throw WireError.malformed }
        if topic == Self.ackTopic {
            if session == sessionID, outstandingAcks.contains(sequence) { acks[sequence] = fields.integer(3) == 1 }
            return
        }
        guard metadata.integer(2) == 2, metadata.contains(.init(1, .fixed64(1.0.bitPattern))),
              let id = fields.integer(3), let index = fields.integer(4), let count = fields.integer(5),
              let type = fields.integer(6), type == 1 || type == 2, fields.bytes(7) == Data("ms-dcg".utf8),
              let raw = fields.bytes(8), !raw.isEmpty, raw.count <= wireLimit else { throw WireError.malformed }
        let single = sequence == 0 && id == 0 && index == 0 && count == 1 && type == 2
        guard single || (sequence > 0 && index > 0 && index <= count && count <= Self.fragmentLimit) else { throw WireError.malformed }
        try sendTopic(1, Self.ackTopic, Proto.encode([base(1, session: session), .init(2, .integer(sequence)),
                                                      .init(3, .integer(1)), .init(5, .bytes(Data("ms-dcg".utf8)))]))
        if single {
            try deliver(raw, type: type)
            return
        }
        let key = DCGKey(session: session, id: id)
        guard !completed.contains(key) else { return }
        guard dcg[key] != nil || dcg.count < 16 else { throw WireError.limitExceeded }
        var assembly = dcg[key] ?? Assembly(count: Int(count), length: wireLimit, tag: Int(type),
                                             deadline: clock.now + .seconds(90))
        guard assembly.count == count, assembly.tag == type else { throw WireError.malformed }
        if let previous = assembly.pieces[Int(index)] {
            guard previous == raw else { throw WireError.malformed }
            return
        }
        guard assembly.bytes <= wireLimit - raw.count,
              dcg.values.reduce(0, { $0 + $1.bytes }) <= 2 * wireLimit - raw.count else { throw WireError.limitExceeded }
        assembly.bytes += raw.count
        assembly.pieces[Int(index)] = raw
        assembly.deadline = clock.now + .seconds(90)
        guard assembly.pieces.count == assembly.count else { dcg[key] = assembly; return }
        dcg[key] = nil
        completed.insert(key)
        completedHistory.append(key)
        if completedHistory.count > 512 { completed.remove(completedHistory.removeFirst()) }
        var joined = Data(capacity: assembly.bytes)
        for index in 1...assembly.count {
            guard let piece = assembly.pieces[index] else { throw WireError.malformed }
            joined += piece
        }
        try deliver(joined, type: type)
    }

    private func deliver(_ raw: Data, type: UInt64) throws {
        let message = try DCGMessage.decode(raw, allowUnderreportedHeaderSize: true)
        guard let route = message.headers["_route"] else { return }
        if route == "/internal/response" { deliverResponse(message); return }
        if route == "/DeviceResourceManager" {
            log.log("Nano received /DeviceResourceManager (\(message.body.count, privacy: .public) bytes, hasRequestID=\(message.headers["_requestId"] != nil, privacy: .public))")
        }
        guard let id = message.headers["_requestId"], let handler = handlers[route] else { return }
        Task {
            guard let result = try? await handler(message) else { return }
            let response = DCGMessage(headers: ["_route": "/internal/response", "_originalRequestId": id,
                "ms-content-type": route == "/Context/Publish" ? "text/json" : "application/x-binary",
                "_rejectionVersion": "1"], body: result)
            let started = ContinuousClock.now
            do {
                try await self.transfer(response, type: type)
                if route == "/DeviceResourceManager" || route == "/Context/Publish" { await responseAcknowledged?(message, result) }
                if route == "/legacy/phonecontent" || route == "/phonecontent" {
                    log.log("Nano legacy content response acknowledged (\(result.count, privacy: .public) bytes)")
                } else if result.count >= 64 * 1024 {
                    let elapsed = started.duration(to: .now).components
                    let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                    log.log("Nano \(route, privacy: .public) response acknowledged (\(result.count, privacy: .public) bytes, \(ms, privacy: .public) ms)")
                }
            } catch {
                if route == "/legacy/phonecontent" || route == "/phonecontent" {
                    log.error("Nano legacy content response failed: \(error.localizedDescription, privacy: .public)")
                } else {
                    log.error("Nano \(route, privacy: .public) response failed (\(result.count, privacy: .public) bytes): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    public func deliverResponse(_ response: DCGMessage) {
        if let id = response.headers["_originalRequestId"], outstandingResponses.contains(id) {
            responses[id] = response
        }
    }

    public func request(route: String, body: Data, legacy: Bool = false, timeout: Int = 10,
                        headers: [String: String] = [:], allowLateRelayResponse: Bool = true) async throws -> DCGMessage {
        guard isReady else { throw NanoError.closed }
        guard outstandingResponses.count < 64 else { throw WireError.limitExceeded }
        let id = UUID().uuidString
        var allHeaders = ["_route": route, "_requestId": id,
            "ms-content-type": "application/x-binary", "_rejectionVersion": "1"]
        for (key, value) in headers { allHeaders[key] = value }
        let request = DCGMessage(headers: allHeaders, body: body)
        outstandingResponses.insert(id)
        defer { outstandingResponses.remove(id); responses[id] = nil }
        let deadline = clock.now + .seconds(timeout)
        do { try await transfer(request, type: legacy ? 1 : 2) }
        catch NanoError.closed where allowLateRelayResponse && allowResponsesAfterClose {
            // The peer can answer over the relay after the UDP socket closes.
        } catch NanoError.timedOut where allowLateRelayResponse && allowResponsesAfterClose {
            // A missing transport ACK does not establish whether the peer applied the request.
        }
        return try await wait(clock.now.duration(to: deadline), stage: "DCG response",
                              afterClose: allowLateRelayResponse) { responses[id] }
    }

    private func transfer(_ message: DCGMessage, type: UInt64) async throws {
        let order = ["_route", "ms-content-type", "x-bt-content", "_requestId", "_originalRequestId", "_rejectionVersion"]
        let ordered = order.filter { message.headers[$0] != nil }
            + message.headers.keys.filter { !order.contains($0) }.sorted()
        let raw = message.encode(headerOrder: ordered)
        let count = (raw.count + 1023) / 1024
        guard raw.count <= wireLimit, count <= Self.fragmentLimit, outstandingAcks.count < 64 else {
            throw WireError.limitExceeded
        }
        messageID += 1
        let id = messageID
        let startSequence = dcgSequence
        dcgSequence += UInt64(count)
        for index in 0..<count {
            let sequence = startSequence + UInt64(index)
            let fragment = Proto.encode([base(2, session: sessionID), .init(2, .integer(sequence)),
                .init(3, .integer(id)), .init(4, .integer(UInt64(index + 1))), .init(5, .integer(UInt64(count))),
                .init(6, .integer(type)), .init(7, .bytes(Data("ms-dcg".utf8))),
                .init(8, .bytes(raw.subdata(in: index * 1024 ..< min((index + 1) * 1024, raw.count))))])
            outstandingAcks.insert(sequence)
            defer { outstandingAcks.remove(sequence); acks[sequence] = nil }
            for attempt in 1...3 {
                try Task.checkCancellation()
                try sendTopic(1, Self.fragmentTopic, fragment)
                do {
                    // Pieces go one at a time, so the poll interval bounds throughput for large messages.
                    guard try await wait(.milliseconds(750), stage: "DCG ACK", poll: .milliseconds(2),
                                         read: { acks[sequence] }) else {
                        throw NanoError.rejected("DCG ACK")
                    }
                    break
                } catch NanoError.timedOut where attempt < 3 { continue }
            }
        }
    }

    private func wait<T>(_ timeout: Duration, stage: String, afterClose: Bool = false,
                         poll: Duration = .milliseconds(15), read: () throws -> T?) async throws -> T {
        let deadline = clock.now + timeout
        while clock.now < deadline {
            try Task.checkCancellation()
            if let result = try read() { return result }
            if socket == nil, !afterClose || !allowResponsesAfterClose { throw NanoError.closed }
            try await Task.sleep(for: poll)
        }
        throw NanoError.timedOut(stage)
    }
}
