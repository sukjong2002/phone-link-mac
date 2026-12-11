import CoreFoundation
import Foundation
import IOKit.ps
import Network
import PLNano
import OSLog
import PLAuth
import PLRelay
import PLWire

private let logger = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Phone")

public struct PhoneStatus: Sendable {
    public enum Network: UInt64, Sendable { case wifi = 1, ethernet = 2, cellular = 3 }
    public let battery: Int?
    public let charging: Bool?
    public let wifi: Bool?
    public let network: Network?
    public let metered: Bool?
}

public struct PhoneWallpaper: Sendable, Equatable {
    public enum Kind: Int, Sendable { case home = 1, lock = 2 }
    public let kind: Kind
    public let id: Int64
    public let data: Data
}

public struct WallpaperResult: Sendable, Equatable {
    public enum Status: Sendable, Equatable { case ok, syncDisabled, needsPermission, unknown(UInt64) }
    public let status: Status
    /// Wallpapers the phone sent. A kind that is missing here has not changed since the cached id.
    public let wallpapers: [PhoneWallpaper]
}

public struct PhoneNotification: Identifiable, Sendable, Equatable {
    public struct Action: Sendable, Equatable {
        public let index: Int32
        public let name: String
        public let isInlineReply: Bool

        public init(index: Int32, name: String, isInlineReply: Bool) {
            self.index = index
            self.name = name
            self.isInlineReply = isInlineReply
        }
    }

    public let id: String
    public let packageName: String
    public let title: String
    public let subtitle: String
    public let body: String
    /// Short text for alerts: the newest message of a conversation, otherwise `body`.
    public let preview: String
    public let app: String
    public let posted: Date
    package let rawPostTime: Date
    public let importance: Int
    public let notificationClass: Int?
    public let isReadOnlyGroupMessage: Bool
    public let flags: Int
    public let featureFlags: Int
    public let actions: [Action]
    package let replyActionIndex: Int32?
    public var canReply: Bool { replyActionIndex != nil }
    public var regularActions: [Action] { actions.filter { !$0.isInlineReply && !$0.name.isEmpty } }
    public var supportsLaunch: Bool { (featureFlags & 2) != 0 }
}

public struct PhoneAttachment: Identifiable, Hashable, Sendable, Codable {
    public let id: Int64
    public let contentType: String
    public let name: String?
    public let size: Int64?
    public let isRCS: Bool
    public var data: Data?

    public init(id: Int64, contentType: String, name: String? = nil, size: Int64? = nil, isRCS: Bool = false, data: Data? = nil) {
        self.id = id
        self.contentType = contentType
        self.name = name
        self.size = size
        self.isRCS = isRCS
        self.data = data
    }
}

public struct PhoneMessage: Identifiable, Sendable, Equatable, Codable {
    public struct ID: Hashable, Sendable, Codable {
        public let value: Int64
        public let isMMS: Bool
        public let isRCS: Bool

        public init(value: Int64, isMMS: Bool, isRCS: Bool = false) {
            self.value = value
            self.isMMS = isMMS
            self.isRCS = isRCS
        }

        enum CodingKeys: String, CodingKey { case value, isMMS, isRCS }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            value = try c.decode(Int64.self, forKey: .value)
            isMMS = try c.decode(Bool.self, forKey: .isMMS)
            isRCS = try c.decodeIfPresent(Bool.self, forKey: .isRCS) ?? false
        }
    }

    public enum BodyPlaceholder: String, Sendable, Equatable, Codable {
        case none
        case multimediaMessage
        case rcsAttachment
    }

    public let id: ID
    public let threadId: Int64
    public let address: String
    public let body: String
    public let bodyPlaceholder: BodyPlaceholder
    public let date: Date
    public let isOutgoing: Bool
    public let isRead: Bool
    public let isRCS: Bool
    /// Content types of the non-text parts of an MMS (for example "image/jpeg").
    public let attachments: [String]
    public let mediaAttachments: [PhoneAttachment]

    public var resolvedBodyPlaceholder: BodyPlaceholder? {
        bodyPlaceholder == .none ? nil : bodyPlaceholder
    }

    public init(id: Int64, threadId: Int64, address: String, body: String, date: Date, isOutgoing: Bool, isRead: Bool,
                isMMS: Bool = false, isRCS: Bool = false, attachments: [String] = [], mediaAttachments: [PhoneAttachment] = [],
                bodyPlaceholder: BodyPlaceholder = .none) {
        self.id = ID(value: id, isMMS: isMMS, isRCS: isRCS)
        self.threadId = threadId
        self.address = address
        self.body = body
        self.bodyPlaceholder = bodyPlaceholder
        self.date = date
        self.isOutgoing = isOutgoing
        self.isRead = isRead
        self.isRCS = isRCS
        self.attachments = attachments
        self.mediaAttachments = mediaAttachments
    }

    enum CodingKeys: String, CodingKey {
        case id, threadId, address, body, bodyPlaceholder, date, isOutgoing, isRead, isRCS, attachments, mediaAttachments
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(ID.self, forKey: .id)
        threadId = try c.decode(Int64.self, forKey: .threadId)
        address = try c.decode(String.self, forKey: .address)
        body = try c.decode(String.self, forKey: .body)
        date = try c.decode(Date.self, forKey: .date)
        isOutgoing = try c.decode(Bool.self, forKey: .isOutgoing)
        isRead = try c.decode(Bool.self, forKey: .isRead)
        isRCS = try c.decodeIfPresent(Bool.self, forKey: .isRCS) ?? id.isRCS
        attachments = try c.decodeIfPresent([String].self, forKey: .attachments) ?? []
        mediaAttachments = try c.decodeIfPresent([PhoneAttachment].self, forKey: .mediaAttachments) ?? []
        if let stored = try c.decodeIfPresent(BodyPlaceholder.self, forKey: .bodyPlaceholder) {
            bodyPlaceholder = stored
        } else {
            let hasAttachments = !attachments.isEmpty || !mediaAttachments.isEmpty
            if hasAttachments && id.isMMS && body == "멀티미디어 메시지" {
                bodyPlaceholder = .multimediaMessage
            } else if hasAttachments && isRCS && body == "RCS 첨부 파일" {
                bodyPlaceholder = .rcsAttachment
            } else {
                bodyPlaceholder = .none
            }
        }
    }
}

public struct PhoneConversation: Identifiable, Sendable, Equatable, Codable {
    public let id: Int64
    public let recipientIds: [String]
    public let addresses: [String]
    public let latestMessage: PhoneMessage?
    public let unreadCount: Int

    public init(id: Int64, recipientIds: [String], addresses: [String], latestMessage: PhoneMessage?, unreadCount: Int) {
        self.id = id
        self.recipientIds = recipientIds
        self.addresses = addresses
        self.latestMessage = latestMessage
        self.unreadCount = unreadCount
    }
}

public enum NotificationChange: Sendable {
    case snapshot([PhoneNotification])
    case posted(PhoneNotification)
    case removed(String)
    case clipboard(ClipboardContent)
    case messagingPending(Int)
    case messagingSnapshot(conversations: [PhoneConversation], messages: [PhoneMessage], complete: Bool)
    case messagingSyncFinished(String?)
    case messageAck(tempId: String, id: Int64)
    case photosSnapshot([PhonePhoto])
    case appIconsSnapshot([String: PhoneAppInfo])
    case fileShareReceived([URL])
    case fileShareFailed
    case debugEvent(String)
}

public actor Phone {
    public enum Role: Sendable { case phoneLink, crossDevice }

    public let role: Role
    private let profile: RegistrationProfile
    private let displayName: @Sendable () -> String
    private let relay: Relay
    private let deviceID: String
    private let event: @Sendable (NotificationChange) async -> Void
    private var notifications: [String: PhoneNotification] = [:]
    private var liveNotificationsAfter: Date?
    private var notificationRefreshTask: Task<Void, any Error>?
    private var refreshNotificationsOverRelay = false
    private var started = false
    private var startedSync = false
    private var macNetwork: (wifi: Bool, kind: PhoneStatus.Network?, metered: Bool)?
    private var receivedMessaging = false
    private var messagingComplete = false
    private var expectedCursors: [MessagingKind: Int64] = [:]
    private var pendingMessaging: [String: MessagingPending] = [:]
    private let messagingStore: MessagingStore?
    private var messaging: MessagingState
    private let photoStore: PhotoStore?
    private var photoState: PhotoState
    private let phoneAppsStore: PhoneAppsStore?
    private var phoneApps: PhoneAppsState
    private var phoneAppsTask: Task<Void, Never>?
    private var advertisedPhoneAppsCursor: Int64?
    private var photosDirty = false
    private var photoSaveTask: Task<Void, Never>?
    private var pendingPhotoOriginals: [Int64: (token: UUID, continuation: CheckedContinuation<Data, any Error>)] = [:]
    private var sendTracker = MessageSendTracker()
    private var awaitingMessaging = false
    private var outgoingClipboard = ClipboardPublications()
    private var incomingClipboard = ClipboardReception()
    private var clipboardEnabled = false
    /// A clipboard publication whose acknowledgement has not reached the phone yet. If the session
    /// drops first, the app hands it to the next session so the copy is not lost.
    private var unconfirmedClipboard: PendingClipboard?
    private var nanoSession: NanoUdpSession?

    private var nanoReady = false
    private var closed = false
    private var establishingNano = false
    private var shareListener: Task<Void, Never>?
    private var shareReceivers: [UUID: Task<Void, Never>] = [:]
    private var activeShareReceives = 0
    private var shareInitHistory: [String] = []

    public var isUsingNano: Bool {
        get async {
            guard nanoReady, let nanoSession else { return false }
            return await nanoSession.isReady
        }
    }

    public func establishNano() async throws -> PhoneStatus {
        guard !closed, !establishingNano else { throw NanoError.closed }
        let previous = nanoSession
        if nanoReady, let previous, await previous.isReady { throw NanoError.rejected("already connected") }
        guard !closed, !establishingNano else { throw NanoError.closed }
        establishingNano = true
        defer { establishingNano = false }
        // Let the initial RelayHub metadata round trip finish before offering another transport.
        // Subsequent batches and features can arrive on either link.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while startedSync, awaitingMessaging, !messagingComplete, clock.now < deadline {
            guard !closed else { throw NanoError.closed }
            try await Task.sleep(for: .milliseconds(100))
        }
        let setup: NanoSetup
        do {
            setup = try NanoSetup(await relay.negotiateNano(), allowLoopback: false)
            logger.log("Nano IpSrtp configuration accepted")
        } catch {
            logger.log("Nano ContextSource negotiation failed: \(String(describing: error), privacy: .public)")
            throw error
        }
        try Task.checkCancellation()
        guard !closed else { throw NanoError.closed }
        let udp = try NanoUdpSession(setup: setup)
        nanoReady = false
        nanoSession = udp
        for (route, handler) in sessionHandlers() { await udp.handle(route, handler: handler) }
        await udp.onResponseAcknowledged { [weak self] request, reply in
            await self?.didAcknowledgeResponse(to: request, reply: reply)
        }
        do {
            try await udp.connect()
            let reply = try await udp.request(route: "/DeviceResourceManager",
                body: Self.drmEnvelope("/devicestatus", resource: 4, request: 1, payload: Data([8, 1])),
                allowLateRelayResponse: false)
            let status = try Self.decodeStatus(Self.drmResponse(reply))
            guard !closed, await udp.isReady else { throw NanoError.closed }
            await relay.forwardUnmatchedResponses { [weak udp, weak previous] reply in
                await udp?.deliverResponse(reply)
                await previous?.deliverResponse(reply)
            }
            guard !closed, await udp.isReady else { throw NanoError.closed }
            nanoReady = true
            shareListener?.cancel()
            shareListener = Task { [weak self] in
                while !Task.isCancelled, await udp.isReady {
                    do {
                        let stream = try await udp.acceptNamedStreams(FileShare.receiveScenario)
                        await self?.receiveShare(over: udp, stream: stream)
                    } catch NanoError.timedOut { continue }
                    catch { return }
                }
            }
            logger.log("Nano /devicestatus direct response confirmed")
            return status
        } catch {
            await udp.close()
            if nanoSession === udp { nanoSession = closed ? nil : previous }
            logger.log("Nano direct link failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    public init(_ credentials: SessionCredentials,
                displayName: @escaping @Sendable () -> String = { RegistrationProfile.defaultDisplayName },
                event: @escaping @Sendable (NotificationChange) async -> Void) throws {
        relay = try Relay(credentials: credentials)
        deviceID = credentials.enrollment.deviceID
        profile = credentials.profile
        self.displayName = displayName
        role = credentials.profile == .crossDevice ? .crossDevice : .phoneLink
        if role == .phoneLink {
            messagingStore = try MessagingStore(enrollment: credentials.enrollment)
            photoStore = try PhotoStore(enrollment: credentials.enrollment)
            phoneAppsStore = try PhoneAppsStore(enrollment: credentials.enrollment)
        } else {
            messagingStore = nil
            photoStore = nil
            phoneAppsStore = nil
        }
        messaging = (try? messagingStore?.load()) ?? MessagingState()
        photoState = (try? photoStore?.load()) ?? PhotoState()
        phoneApps = (try? phoneAppsStore?.load()) ?? PhoneAppsState()
        self.event = event
    }

    public static func cachedMessaging(for enrollment: Enrollment) -> (conversations: [PhoneConversation], messages: [PhoneMessage])? {
        (try? MessagingStore(enrollment: enrollment).load())?.snapshot
    }

    public static func clearCachedMessaging(for enrollment: Enrollment) throws {
        try MessagingStore(enrollment: enrollment).clear()
    }

    public static func cachedPhotos(for enrollment: Enrollment) -> [PhonePhoto]? {
        (try? PhotoStore(enrollment: enrollment).load())?.snapshot
    }

    public static func clearCachedPhotos(for enrollment: Enrollment) throws {
        try PhotoStore(enrollment: enrollment).clear()
    }

    public static func cachedAppIcons(for enrollment: Enrollment) -> [String: PhoneAppInfo]? {
        (try? PhoneAppsStore(enrollment: enrollment).load())?.byPackage
    }

    public static func clearCachedPhoneApps(for enrollment: Enrollment) throws {
        try PhoneAppsStore(enrollment: enrollment).clear()
    }

    public func updateMacNetwork(_ path: NWPath) {
        guard path.status == .satisfied else { macNetwork = (false, nil, false); return }
        let wifi = path.usesInterfaceType(.wifi)
        let kind: PhoneStatus.Network?
        if wifi { kind = .wifi }
        else if path.usesInterfaceType(.wiredEthernet) { kind = .ethernet }
        else if path.usesInterfaceType(.cellular) { kind = .cellular }
        else { kind = nil }
        macNetwork = (wifi, kind, path.isExpensive || path.isConstrained)
    }

    public var isConnected: Bool { get async { await relay.isOpen } }
    public var isReceivingFiles: Bool { activeShareReceives > 0 || !shareReceivers.isEmpty }

    public func connect(wakePeer: Bool = false) async throws -> PhoneStatus {
        guard !closed else { throw RelayError.disconnected }
        guard !started else { throw RelayError.rejected }
        started = true
        for (route, handler) in sessionHandlers() { await relay.handle(route, handler: handler) }
        await relay.onResponseAcknowledged { [weak self] request, reply in
            await self?.didAcknowledgeResponse(to: request, reply: reply)
        }
        try await relay.connect(wakePeer: wakePeer)
        try Task.checkCancellation()
        guard role == .phoneLink else {
            // CrossDevice validates status directly on Nano; don't require a second round trip on RelayHub.
            return PhoneStatus(battery: nil, charging: nil, wifi: nil, network: nil, metered: nil)
        }
        return try await status()
    }

    private func sessionHandlers() -> [String: Relay.Handler] {
        let drm: Relay.Handler = { [weak self] message in try await self?.answerDeviceRequest(message.body) }
        if role == .crossDevice { return ["/DeviceResourceManager": drm] }
        let content: Relay.Handler = { [weak self] message in try await self?.receiveContent(message.body) }
        return [
            "/legacy/phonecontent": content, "/phonecontent": content, "/chat/v1": content,
            "/Context/Publish": { [weak self] message in
                await self?.noteContextPublish(message.body)
                return Data("{}".utf8)
            },
            "/DeviceResourceManager": drm
        ]
    }

    /// Asks the phone for its home and lock screen wallpapers. Pass the ids you already hold so the
    /// phone can skip images that have not changed.
    public func wallpapers(cachedIDs: [PhoneWallpaper.Kind: Int64] = [:]) async throws -> WallpaperResult {
        let entries = [PhoneWallpaper.Kind.home, .lock].map { kind -> Proto.Field in
            var fields: [Proto.Field] = []
            if let id = cachedIDs[kind] { fields.append(.init(1, .integer(UInt64(bitPattern: id)))) }
            fields.append(.init(2, .integer(UInt64(kind.rawValue))))
            return .init(1, .bytes(Proto.encode(fields)))
        }
        let fields = try await drm("/wallpaper", resource: 5, request: 1, payload: Proto.encode(entries))
        return Self.parseWallpapers(fields)
    }

    package static func parseWallpapers(_ fields: [Proto.Field]) -> WallpaperResult {
        var items: [PhoneWallpaper] = []
        for field in fields where field.number == 1 {
            guard case let .bytes(entry) = field.value, let values = try? Proto.decode(entry),
                  let rawKind = values.integer(2), let kind = PhoneWallpaper.Kind(rawValue: Int(rawKind)),
                  let payload = values.bytes(3), !payload.isEmpty else { continue }
            items.append(PhoneWallpaper(kind: kind, id: Int64(bitPattern: values.integer(1) ?? 0), data: payload))
        }
        let status: WallpaperResult.Status
        switch fields.integer(2) {
        case 1?, nil: status = .ok
        case 2?: status = .syncDisabled
        case 3?: status = .needsPermission
        case let other?: status = .unknown(other)
        }
        return WallpaperResult(status: status, wallpapers: items)
    }

    public func close() async {
        closed = true
        notificationRefreshTask?.cancel()
        outgoingClipboard = ClipboardPublications()
        incomingClipboard = ClipboardReception()
        nanoReady = false
        shareListener?.cancel()
        shareListener = nil
        phoneAppsTask?.cancel()
        phoneAppsTask = nil
        for receiver in shareReceivers.values { receiver.cancel() }
        for (_, pending) in pendingPhotoOriginals { pending.continuation.resume(throwing: RelayError.disconnected) }
        pendingPhotoOriginals.removeAll()
        await nanoSession?.close()
        nanoSession = nil
        await relay.close()
        // Write out thumbnails that are still waiting for the batched save.
        let save = photoSaveTask
        save?.cancel()
        await save?.value
    }

    /// Thumbnails arrive 25 at a time and the cache is one sealed file, so a save per batch would
    /// rewrite the whole file dozens of times in a row. Batches are gathered for a few seconds and
    /// written once, off the actor so protocol traffic keeps flowing.
    private func schedulePhotoSave() {
        photosDirty = true
        guard photoSaveTask == nil else { return }
        photoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            await self?.writePhotos()
        }
    }

    private func writePhotos() async {
        while photosDirty {
            photosDirty = false
            let state = photoState
            guard let store = photoStore else { break }
            await Task.detached(priority: .utility) {
                do { try store.save(state) }
                catch { logger.error("Photo cache save failed: \(error.localizedDescription, privacy: .public)") }
            }.value
        }
        photoSaveTask = nil
    }

    private func request(_ route: String, body: Data, legacy: Bool = false, timeout: Int = 10,
                         headers: [String: String] = [:]) async throws -> DCGMessage {
        if role == .crossDevice {
            guard route == "/DeviceResourceManager", !legacy,
                  (try? Proto.decode(body).bytes(4)) == Data("/devicestatus".utf8) else { throw RelayError.rejected }
        }
        if nanoReady, let nanoSession, await nanoSession.isReady {
            return try await nanoSession.request(route: route, body: body, legacy: legacy, timeout: timeout, headers: headers)
        }
        return try await relay.requestMessage(route: route, body: body, legacy: legacy, timeout: timeout, headers: headers)
    }

    private static func drmEnvelope(_ path: String, resource: UInt64, request: UInt64, payload: Data) -> Data {
        var fields: [Proto.Field] = [.init(1, .integer(resource)), .init(2, .integer(request))]
        if !payload.isEmpty { fields.append(.init(3, .bytes(payload))) }
        if !path.isEmpty { fields.append(.init(4, .bytes(Data(path.utf8)))) }
        return Proto.encode(fields)
    }

    private static func drmPayload(_ response: DCGMessage) throws -> Data {
        let fields = try Proto.decode(response.body)
        if let responseType = fields.integer(2), responseType != 1 { throw RelayError.rejected }
        guard let body = fields.bytes(1) else { throw RelayError.rejected }
        return body
    }

    private static func drmResponse(_ response: DCGMessage) throws -> [Proto.Field] {
        try Proto.decode(try drmPayload(response))
    }

    private func drm(_ path: String, resource: UInt64, request: UInt64, payload: Data, timeout: Int = 10) async throws -> [Proto.Field] {
        try await Self.drmResponse(self.request("/DeviceResourceManager",
            body: Self.drmEnvelope(path, resource: resource, request: request, payload: payload), timeout: timeout))
    }

    private func drmData(_ path: String, resource: UInt64, request: UInt64, payload: Data, timeout: Int = 10) async throws -> Data {
        try Self.drmPayload(try await self.request("/DeviceResourceManager",
            body: Self.drmEnvelope(path, resource: resource, request: request, payload: payload), timeout: timeout))
    }

    public func makeFileCatalog() -> PhoneFileCatalog {
        PhoneFileCatalog { [weak self] payload, timeout in
            guard let self else { throw RelayError.disconnected }
            return try await self.drm("", resource: 1, request: 1, payload: payload, timeout: timeout)
        }
    }

    public func download(_ file: PhoneFile, to directory: URL) async throws -> URL {
        guard role == .phoneLink else { throw RelayError.rejected }
        guard !file.isDirectory, file.size > 0, UInt64(file.size) <= FileDownload.maxSize else {
            throw PhoneFileError.unsupportedSize
        }
        guard nanoReady, let nanoSession, await nanoSession.isReady else {
            throw PhoneFileError.directConnectionRequired
        }
        let stream = try await nanoSession.openNamedStreams(FileDownload.scenario)
        do {
            let result = try await FileDownload.receive(name: file.name, streamID: file.uri, size: UInt64(file.size),
                                                        over: nanoSession, stream: stream, directory: directory)
            await nanoSession.close(stream)
            return result
        } catch {
            await nanoSession.close(stream)
            throw error
        }
    }

    public func shareFiles(_ urls: [URL]) async throws {
        guard role == .phoneLink else { throw RelayError.rejected }
        guard nanoReady, let nanoSession, await nanoSession.isReady else {
            throw PhoneFileError.directConnectionRequired
        }
        let payload = Proto.encode([.init(1, .bytes(Data([2])))])
        for kind: UInt64 in [1, 4] {
            let permission = try await drm("", resource: 3, request: kind, payload: payload)
            let status = permission.integer(1) ?? 0
            guard status == 1 else {
                logger.log("PL file share permission rejected: \(status, privacy: .public)")
                throw PhoneFileError.rejected(status)
            }
        }
        logger.log("PL file share permission accepted")
        let stream = try await nanoSession.openNamedStreams(FileShare.sendScenario)
        do {
            try await FileShare.send(urls, over: nanoSession, stream: stream)
            await nanoSession.close(stream)
            logger.log("PL outgoing file share completed")
        } catch {
            await nanoSession.close(stream)
            throw error
        }
    }

    private func didAnswerShareInit(_ body: Data, reply: Data) async {
        guard !closed, nanoReady, let nanoSession, await nanoSession.isReady, !closed,
              let request = try? Proto.decode(body), let path = request.bytes(4),
              path.starts(with: FileShare.initPath.utf8),
              let id = FileShare.incomingID(request), !shareInitHistory.contains(id),
              let fields = try? Proto.decode(reply), let payload = fields.bytes(1),
              (try? Proto.decode(payload).integer(2)) == 1 else { return }
        shareInitHistory.append(id)
        if shareInitHistory.count > 64 { shareInitHistory.removeFirst() }
        let task = UUID()
        shareReceivers[task] = Task { [weak self] in
            do {
                let stream = try await nanoSession.openNamedStreams(FileShare.receiveScenario)
                await self?.receiveShare(over: nanoSession, stream: stream)
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { await self?.event(.fileShareFailed) }
            }
            await self?.forgetShareReceiver(task)
        }
    }

    private func receiveShare(over nano: NanoUdpSession, stream: NanoUdpSession.NamedStreams) async {
        activeShareReceives += 1
        defer { activeShareReceives -= 1 }
        do {
            logger.log("\(self.profile.clientType, privacy: .public) incoming file share started")
            let directory = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
            let files = try await FileShare.receive(over: nano, stream: stream, directory: directory)
            logger.log("\(self.profile.clientType, privacy: .public) incoming file share completed: \(files.count, privacy: .public)")
            if !closed { await event(.fileShareReceived(files)) }
        } catch is CancellationError {
        } catch {
            logger.error("\(self.profile.clientType, privacy: .public) incoming file share failed: \(String(describing: error), privacy: .public)")
            if !closed { await event(.fileShareFailed) }
        }
        await nano.close(stream)
    }

    private func forgetShareReceiver(_ id: UUID) { shareReceivers[id] = nil }

    private func didAcknowledgeResponse(to request: DCGMessage, reply: Data) async {
        switch request.headers["_route"] {
        case "/Context/Publish" where role == .phoneLink:
            if let id = try? Self.clipboardPublicationID(request.body) {
                if unconfirmedClipboard?.id == id { unconfirmedClipboard = nil }
                receiveClipboardPublication(id)
            } else if let entries = try? PhoneAppsWire.decodeSyncPublication(request.body) {
                let latest = entries.filter { $0.contentType == "phoneApps" }.map(\.sequence).max()
                if let latest, latest > phoneApps.cursor {
                    advertisedPhoneAppsCursor = max(advertisedPhoneAppsCursor ?? latest, latest)
                    logger.log("PhoneApps sync advertisement received: seq=\(latest, privacy: .public)")
                    Task { [weak self] in await self?.syncPhoneApps() }
                }
            }
        case "/DeviceResourceManager":
            if let fields = try? Proto.decode(request.body),
               fields.bytes(4) == Data("/remotedevicestatus".utf8) {
                let hex = reply.map { String(format: "%02x", $0) }.joined()
                logger.log("\(self.profile.clientType, privacy: .public) Mac status response acknowledged: \(hex, privacy: .public)")
            }
            await didAnswerShareInit(request.body, reply: reply)
        default: break
        }
    }

    private static func clipboardPublicationID(_ body: Data) throws -> String? {
        let envelope = try Proto.decode(body)
        guard envelope.integer(1) == 9, let payload = envelope.bytes(4) else { return nil }
        let publication = try Proto.decode(payload)
        for number in [1, 2] {
            guard let bytes = publication.bytes(number) else { continue }
            let fields = try Proto.decode(bytes)
            if fields.integer(2) == 6, let id = fields.bytes(3),
               let text = String(data: id, encoding: .utf8), !text.isEmpty { return text }
        }
        return nil
    }

    private func noteContextPublish(_ body: Data) {
        guard !closed, clipboardEnabled, let id = try? Self.clipboardPublicationID(body) else { return }
        unconfirmedClipboard = PendingClipboard(id: id)
        logger.log("Clipboard publication received")
    }

    /// Returns the clipboard publication that arrived but was never acknowledged, if any.
    public func takeUnconfirmedClipboard() -> PendingClipboard? {
        defer { unconfirmedClipboard = nil }
        return unconfirmedClipboard
    }

    /// Fetches a clipboard publication that an earlier session received but could not acknowledge.
    public func resumeClipboard(_ pending: PendingClipboard, now: ContinuousClock.Instant = .now) {
        guard pending.isFresh(at: now) else {
            logger.log("Clipboard publication from the previous session expired")
            return
        }
        logger.log("Resuming clipboard publication from the previous session")
        receiveClipboardPublication(pending.id)
    }

    private func receiveClipboardPublication(_ id: String) {
        guard !closed, clipboardEnabled, let request = incomingClipboard.start(id) else { return }
        logger.log("Clipboard publication acknowledged")
        Task { [weak self] in await self?.fetchClipboard(id, publication: request) }
    }

    private func fetchClipboard(_ id: String, publication: UUID) async {
        let request = Proto.encode([.init(1, .integer(1)), .init(2, .bytes(Data(id.utf8)))])
        let fields: [Proto.Field]
        do {
            fields = try await drm("/clipboard", resource: 4, request: 1, payload: request, timeout: 30)
        } catch {
            incomingClipboard.failed(publication)
            logger.log("Clipboard lookup failed: \(String(describing: error), privacy: .public)")
            return
        }
        guard fields.integer(2) == 1, fields.bytes(3) == Data(id.utf8) else {
            incomingClipboard.failed(publication)
            logger.log("Clipboard lookup did not return the matching text response: status=\(fields.integer(2) ?? 0, privacy: .public), idMatch=\(fields.bytes(3) == Data(id.utf8), privacy: .public), error=\(fields.integer(4) ?? 0, privacy: .public)")
            return
        }
        guard !closed, clipboardEnabled, incomingClipboard.isCurrent(publication) else { return }
        let (content, summary) = ClipboardItems.content(fields)
        guard let content else {
            incomingClipboard.failed(publication)
            logger.log("Clipboard response had no usable item: \(summary, privacy: .public)")
            return
        }
        await event(.clipboard(content))
        logger.log("Clipboard content received (text=\(content.plain != nil, privacy: .public), html=\(content.html != nil, privacy: .public), image=\(content.image != nil, privacy: .public)): \(summary, privacy: .public)")
    }

    public func setClipboardEnabled(_ enabled: Bool) {
        clipboardEnabled = enabled && !closed && role == .phoneLink
        if !clipboardEnabled {
            outgoingClipboard = ClipboardPublications()
            incomingClipboard = ClipboardReception()
        }
    }

    public func publishClipboard(_ text: String) async throws {
        guard !text.isEmpty, text.utf8.count <= ClipboardItems.plainLimit else { return }
        try await publishClipboard(ClipboardContent(plain: text))
    }

    /// Publishes Mac clipboard text or an encoded image (PNG or JPEG) for the phone to fetch.
    public func publishClipboard(_ content: ClipboardContent) async throws {
        guard !closed, clipboardEnabled else { return }
        if let image = content.image {
            guard !image.isEmpty, image.count <= ClipboardItems.imageLimit else { return }
        } else {
            guard let text = content.plain, !text.isEmpty, text.utf8.count <= ClipboardItems.plainLimit else { return }
        }
        let id = Data(UUID().uuidString.utf8)
        outgoingClipboard.insert(content, id: id)
        let item = Proto.encode([.init(2, .integer(6)), .init(3, .bytes(id))])
        let sub = Proto.encode([.init(1, .bytes(item))])
        let body = Proto.encode([.init(1, .integer(9)), .init(2, .bytes(Data(deviceID.utf8))),
            .init(3, .bytes(Data(UUID().uuidString.utf8))), .init(4, .bytes(sub)),
            .init(5, .integer(1)), .init(6, .integer(1))])
        // The phone fetches the contents separately after acknowledging the publication.
        do {
            try await relay.publishContext(body)
            logger.log("Mac clipboard publication transport acknowledged (image=\(content.image != nil, privacy: .public))")
        } catch {
            logger.log("Mac clipboard publication transport unconfirmed")
            throw error
        }
    }

    package func answerDeviceRequest(_ data: Data) async throws -> Data? {
        let request = try Proto.decode(data)
        let resource = request.integer(1) ?? 0
        let operation = request.integer(2) ?? 0
        let path = request.bytes(4)
        let explicitRoute = path.flatMap { String(data: $0, encoding: .utf8) }?.prefix { $0 != "?" }
        // Windows resolves a pathless WALLPAPER GET to /wallpaper.
        let implicitWallpaper = resource == 5 && operation == 1 && (path?.isEmpty ?? true)
        let route = implicitWallpaper ? "/wallpaper" : explicitRoute
        let pathField = path.map { $0.isEmpty ? "empty" : "present" } ?? "omitted"
        let logPath = route.map { String($0.prefix(256)) } ?? "none"
        logger.log("\(self.profile.clientType, privacy: .public) DRM request: res=\(resource, privacy: .public), req=\(operation, privacy: .public), path=\(logPath, privacy: .public), pathField=\(pathField, privacy: .public)")
        let reply: Data
        if route == "/wallpaper" {
            guard !closed else { return nil }
            reply = await MacWallpaper.currentReply()
            guard !closed else { return nil }
        } else if resource == 10, path == nil || path == Data("/remotecontrol".utf8) {
            reply = Data([8, 3])
        } else if let path, path.starts(with: FileShare.initPath.utf8) {
            let ready = await isUsingNano
            return FileShare.initResponse(request, available: ready && !closed)
        } else if resource == 4, operation == 1,
                  path == Data("/remotedevicestatus".utf8) || (role == .crossDevice && path == Data("/devicestatus".utf8)) {
            var battery: UInt64?
            var charging = false
            if let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
               let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] {
                for source in sources {
                    guard let properties = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue()
                            as? [String: Any],
                          properties[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
                    if let charge = properties[kIOPSCurrentCapacityKey] as? Int,
                       let maximum = properties[kIOPSMaxCapacityKey] as? Int, maximum > 0, charge >= 0 {
                        let percent = min(100, Double(charge) / Double(maximum) * 100)
                        battery = UInt64(percent.rounded())
                    }
                    charging = properties[kIOPSIsChargingKey] as? Bool == true
                    break
                }
            }
            logger.log("\(self.profile.clientType, privacy: .public) Mac status reply: battery=\(battery.map(String.init) ?? "unknown", privacy: .public), charging=\(charging, privacy: .public), networkAvailable=\(self.macNetwork != nil, privacy: .public)")
            return Self.remoteDeviceStatusReply(battery: battery, charging: charging,
                                                powerSave: ProcessInfo.processInfo.isLowPowerModeEnabled, network: macNetwork)
        } else {
            // Android waits for WEA clipboard status before applying the PC battery and network state.
            return try answerClipboard(data)
        }
        return Proto.encode([.init(1, .bytes(reply)), .init(2, .integer(1))])
    }

    package static func remoteDeviceStatusReply(battery: UInt64?, charging: Bool, powerSave: Bool,
                                                 network: (wifi: Bool, kind: PhoneStatus.Network?, metered: Bool)?) -> Data {
        var status: [Proto.Field] = []
        if let battery { status.append(.init(1, .integer(battery))) }
        if charging { status.append(.init(2, .integer(1))) }
        if powerSave { status.append(.init(3, .integer(1))) }
        if let network {
            status.append(.init(12, .integer(network.wifi ? 1 : 0)))
            if let kind = network.kind { status.append(.init(16, .integer(kind.rawValue))) }
            if network.metered { status.append(.init(17, .integer(1))) }
        }
        let reply = status.isEmpty ? Data([8, 2]) : Proto.encode([.init(1, .integer(1)), .init(2, .bytes(Proto.encode(status)))])
        return Proto.encode([.init(1, .bytes(reply)), .init(2, .integer(1))])
    }

    private func answerClipboard(_ data: Data) throws -> Data? {
        guard !closed else { return nil }
        let envelope = try Proto.decode(data)
        guard envelope.integer(1) == 4, envelope.integer(2) == 1,
              envelope.bytes(4) == Data("/clipboard".utf8), let body = envelope.bytes(3) else { return nil }
        return try Self.clipboardReply(body, enabled: clipboardEnabled) { id in
            let content = outgoingClipboard.content(for: id)
            if let content {
                logger.log("Phone requested the Mac clipboard publication (image=\(content.image != nil, privacy: .public))")
            } else {
                logger.log("Clipboard lookup miss for id bytes=\(id.count, privacy: .public)")
            }
            return content
        }
    }

    package nonisolated static func clipboardReply(_ body: Data, enabled: Bool, lookup: (Data) -> ClipboardContent?) throws -> Data? {
        let request = try Proto.decode(body)
        let kind = request.integer(1) ?? 0
        guard let id = request.bytes(2) else {
            logger.log("Clipboard request shape mismatch: kind=\(kind, privacy: .public), hasId=false")
            return nil
        }
        if kind == 5 {
            logger.log("Phone requested clipboard feature status: enabled=\(enabled, privacy: .public)")
            let reply = Proto.encode([.init(2, .integer(enabled ? 8 : 9)), .init(3, .bytes(id))])
            return Proto.encode([.init(1, .bytes(reply)), .init(2, .integer(1))])
        }
        guard enabled else { return nil }
        guard kind == 1 else {
            logger.log("Clipboard request shape mismatch: kind=\(kind, privacy: .public), hasId=true")
            return nil
        }
        guard let content = lookup(id) else { return nil }
        // An image goes alone, as the phone sends its own image copies.
        let item: Data
        if let image = content.image {
            item = Proto.encode([.init(1, .integer(1)), .init(3, .bytes(image))])
        } else if let text = content.plain {
            item = Proto.encode([.init(1, .integer(2)), .init(2, .bytes(Data(text.utf8)))])
        } else {
            return nil
        }
        let reply = Proto.encode([.init(1, .bytes(item)), .init(2, .integer(1)), .init(3, .bytes(id))])
        return Proto.encode([.init(1, .bytes(reply)), .init(2, .integer(1))])
    }

    public func status() async throws -> PhoneStatus {
        let fields = try await drm("/devicestatus", resource: 4, request: 1, payload: Data([8, 1]))
        return try Self.decodeStatus(fields)
    }

    package static func decodeStatus(_ fields: [Proto.Field]) throws -> PhoneStatus {
        guard fields.integer(1) == 1, let body = fields.bytes(2) else { throw RelayError.rejected }
        let status = try Proto.decode(body)
        return PhoneStatus(battery: status.integer(1).flatMap(Int.init(exactly:)),
                           charging: status.integer(2).map { $0 == 1 },
                           wifi: status.integer(12).map { $0 != 0 },
                           network: status.integer(16).flatMap(PhoneStatus.Network.init(rawValue:)),
                           metered: status.integer(17).map { $0 != 0 })
    }

    public func ring(_ start: Bool) async throws {
        let fields = try await drm("/ringmyphone", resource: 7, request: 2, payload: Data([8, start ? 1 : 2]))
        let result = fields.integer(1) ?? 0
        logger.log("Ring command \(start ? "start" : "stop", privacy: .public) response: \(result, privacy: .public)")
        guard result == 1 else { throw RelayError.rejected }
    }

    private func legacy(_ route: String, _ entries: [ValueEntry], vector: String? = nil,
                        headers: [String: String] = [:], timeout: Int = 10) async throws -> DCGMessage {
        try await request(route, body: legacyBody(entries, vector: vector), legacy: true, timeout: timeout, headers: headers)
    }

    private func legacyBody(_ entries: [ValueEntry], vector: String? = nil) throws -> Data {
        let vector = vector ?? Data((0..<12).map { _ in UInt8.random(in: 0...255) }).base64EncodedString() + ".0"
        return try ValueSet.encode([.init("correlationVector", .string(vector))] + entries + [
            .init("displayName", .string(displayName())), .init("appVersion", .string(profile.appVersion)),
            .init("installationId", .string(deviceID)), .init("contractVersion", .double(3.99))
        ])
    }

    private var rcsReceiveEnabled: Bool {
        ((messaging.messagingCapabilities ?? 0) & 2) != 0
    }

    private var rcsSendEnabled: Bool {
        rcsReceiveEnabled && ((messaging.messagingCapabilities ?? 0) & 4) != 0
    }

    private func messagingConfigurationEntries(rcsReceive: Bool, rcsSend: Bool) -> [ValueEntry] {
        var entries: [ValueEntry] = [
            .init("MessagingSync", .bool(true)),
            .init("MessagingSend", .bool(true)),
            .init("MessagingMassText", .bool(true)),
            .init("MessagingRcsReceive", .bool(rcsReceive)),
            .init("MessagingRcsSend", .bool(rcsSend))
        ]
        if rcsReceive {
            entries.append(.init("MessagingRcsUnsupportedMessageTypes", .int32s([10, 9])))
        }
        return entries
    }

    private func requireSuccess(_ response: DCGMessage) throws {
        if response.headers["result"] == "0" { return }
        guard response.headers["result"] == nil,
              try ValueSet.decode(response.body).first(where: { $0.key == "result" })?.value == .int32(0) else {
            throw RelayError.rejected
        }
    }

    public func synchronize() async throws {
        guard role == .phoneLink, !startedSync else { return }
        startedSync = true
        let resumed = messaging.current.count
        logger.log("Messaging sync request: \(resumed, privacy: .public) saved cursors")
        _ = try await drm("", resource: 3, request: 1, payload: Data([10, 3, 1, 2, 3]))
        _ = try await legacy("/permission", [
            .init("contentType", .string("permission")), .init("permissionType", .int32(64)),
            .init("silent", .bool(true)), .init("permissionSessionId", .string(UUID().uuidString))
        ])
        _ = try? await legacy("/permission", [], headers: ["x-bt-content": "map/requestPermission"])
        let savedCaps = messaging.messagingCapabilities ?? 0
        let initialRcsReceive = (savedCaps & 2) != 0
        let initialRcsSend = initialRcsReceive && (savedCaps & 4) != 0
        let resetParticipants = (savedCaps & 32) != 0 && messaging.canonicalAddresses.isEmpty
        let activeKinds = MessagingKind.activeCases(rcsEnabled: initialRcsReceive)
        let connectVector = Data((0..<12).map { _ in UInt8.random(in: 0...255) }).base64EncodedString() + ".0"
        let sequenceEntries: [ValueEntry] = [.init("media_info", .int64(photoState.cursor))] + activeKinds.map { kind in
            let cursor: Int64
            if resetParticipants && [.sms, .mms, .rcsChat, .rcsFileTransfer].contains(kind) {
                cursor = -1
            } else {
                cursor = messaging.current[kind] ?? -1
            }
            return .init(kind.rawValue, .int64(cursor))
        }
        let configEntries: [ValueEntry] = [
            .init("AudioInfoSyncEnabled", .bool(false)), .init("MediaInfoSync", .bool(true)),
            .init("PhotosLegacySync", .bool(false)), .init("MediaInfoSnapshotSize", .int32(2000)),
            .init("AutoHydratedThumbnailsCount", .int32(25)),
            .init("SequencedContentSyncs", .bool(true)),
            .init("ContentTransferCopyPaste", .bool(clipboardEnabled))
        ] + messagingConfigurationEntries(rcsReceive: initialRcsReceive, rcsSend: initialRcsSend)
        let response = try await legacy("/connect/v1", [
            .init("contentType", .string("connect")),
            .init("sequenceNumbers", .set(sequenceEntries)),
            .init("configuration", .set(configEntries)),
            .init("attributes", .set([.init("displayName", .string(displayName()))])),
            .init("operation", .int32(3)),
            .init("notificationKeysCount", .int32(0)), .init("notificationKeys", .strings([])),
            .init("postTimes", .int64s([])), .init("supportsNotificationSyncCompletion", .bool(true))
        ], vector: connectVector, headers: ["x-bt-content": "ecr/action"], timeout: 120)
        try requireSuccess(response)
        let fields = Dictionary(uniqueKeysWithValues: try ValueSet.decode(response.body).map { ($0.key, $0.value) })
        let permission: Bool?
        if case let .set(permissions)? = fields["permissions"],
           case let .bool(value)? = permissions.first(where: { $0.key == "messaging" })?.value {
            permission = value
        } else {
            permission = nil
        }
        let photoPermission: Bool?
        if case let .set(permissions)? = fields["permissions"],
           case let .bool(value)? = permissions.first(where: { $0.key == "photos" })?.value {
            photoPermission = value
        } else {
            photoPermission = nil
        }
        if case let .set(caps)? = fields["capabilities"],
           let rawMsgCaps = caps.first(where: { $0.key == "messaging" })?.value {
            let msgCaps: Int32?
            switch rawMsgCaps {
            case let .int32(v): msgCaps = v
            case let .int64(v): msgCaps = Int32(exactly: v)
            default: msgCaps = nil
            }
            if let msgCaps {
                messaging.messagingCapabilities = msgCaps
                try? messagingStore?.save(messaging)
            }
        }
        var notificationCapability: Int32?
        if case let .set(caps)? = fields["capabilities"],
           let rawNotifCaps = caps.first(where: { $0.key == "notifications" })?.value {
            switch rawNotifCaps {
            case let .int32(v): notificationCapability = v
            case let .int64(v): notificationCapability = Int32(exactly: v)
            default: notificationCapability = nil
            }
        }
        if let notificationCapability, (notificationCapability & 2) == 0 {
            Task { [weak self] in try? await self?.refreshNotifications() }
        }
        for kind in MessagingKind.allCases {
            if case let .int64(cursor)? = fields[kind.rawValue] { expectedCursors[kind] = cursor }
            else { expectedCursors[kind] = -1 }
        }
        let advertised = expectedCursors.filter { $0.value != -1 }.map { $0.key.rawValue }.sorted()
        logger.log("Messaging connect accepted. Permission: \(String(describing: permission), privacy: .public), rcsReceive: \(self.rcsReceiveEnabled, privacy: .public), cursor keys: \(advertised.joined(separator: ","), privacy: .public)")
        liveNotificationsAfter = .now
        if photoPermission != false {
            Task { [weak self] in await self?.syncMediaInfo(relatedVector: connectVector) }
        }
        if permission == false {
            awaitingMessaging = false
            messagingComplete = true
            await event(.messagingSyncFinished(PLL10n.string("phone.messaging.permissionOff", fallback: "Messages permission is turned off on your phone.")))
            return
        }
        let upToDate = Self.cursorsAreUpToDate(saved: messaging.current, expected: expectedCursors)
        logger.log("Messaging cursors up-to-date: \(upToDate, privacy: .public)")
        let rcsNewlyEnabled = rcsReceiveEnabled && !initialRcsReceive
        if rcsNewlyEnabled || (!upToDate && messaging.conversations.isEmpty) {
            Task { [weak self] in try? await self?.requestAllMessages() }
        }
        guard !receivedMessaging else { return }
        if upToDate {
            awaitingMessaging = false
            messagingComplete = true
            await event(.messagingSyncFinished(nil))
            return
        }
        awaitingMessaging = true
        await event(.debugEvent(PLL10n.string("phone.messaging.waitingHistory", fallback: "Connection accepted · Waiting for messages from your phone")))
    }

    public func requestAllMessages() async throws {
        let rcs = rcsReceiveEnabled
        var subcontentTypes = ["messages", "messagesMms", "conversations", "subscriptions", "messagesMmsMedia"]
        if rcs {
            subcontentTypes += ["messagesRcsChat", "messagesRcsFileTransfer", "conversationsRcs"]
        }
        logger.log("Requesting full messaging sync via /chat/v1 (rcs=\(rcs, privacy: .public))")
        let response = try await legacy("/chat/v1", [
            .init("contentType", .string("messaging")),
            .init("subcontentTypes", .strings(subcontentTypes)),
            .init("configuration", .set(messagingConfigurationEntries(rcsReceive: rcs, rcsSend: rcsSendEnabled)))
        ], timeout: 120)
        try requireSuccess(response)
        let fields = try MessagingBatch.map(ValueSet.decode(response.body))
        if MessagingKind.allCases.contains(where: { fields[$0.group] != nil }) {
            _ = try await receiveMessaging(fields, bytes: response.body.count)
        }
    }

    public func downloadMessageAttachment(message: PhoneMessage, attachment: PhoneAttachment) async throws -> Data {
        if let cached = attachment.data, !cached.isEmpty { return cached }
        let rcs = rcsReceiveEnabled
        var entries: [ValueEntry] = [
            .init("contentType", .string("messaging")),
            .init("subcontentTypes", .strings(["messagesMmsMedia"])),
            .init("requestedItems", .int32(1)),
            .init("configuration", .set(messagingConfigurationEntries(rcsReceive: rcs, rcsSend: rcsSendEnabled)))
        ]
        if attachment.isRCS {
            entries.append(.init("messagingRcsFileTransferMediaIds", .int64s([attachment.id])))
        } else {
            entries.append(.init("messagingMmsPartIds", .int64s([attachment.id])))
        }
        let response = try await legacy("/chat/v1", entries, timeout: 60)
        try requireSuccess(response)
        let fields = try MessagingBatch.map(ValueSet.decode(response.body))
        if MessagingKind.allCases.contains(where: { fields[$0.group] != nil }) || fields["mmsParts"] != nil {
            let batch = try MessagingBatch(fields)
            try Self.applyMessagingRows(batch, into: &messaging, advertised: [:])
            try messagingStore?.save(messaging)
            let snapshot = messaging.snapshot
            await event(.messagingSnapshot(conversations: snapshot.conversations, messages: snapshot.messages,
                                           complete: messagingComplete))
            if let updated = messaging.messages[message.id]?.mediaAttachments.first(where: { $0.id == attachment.id }),
               let bytes = updated.data, !bytes.isEmpty {
                return bytes
            }
        }
        throw RelayError.timedOut
    }

    public func saveMessageAttachment(message: PhoneMessage, attachment: PhoneAttachment, to directory: URL,
                                      fallbackExtension: String = "bin") async throws -> URL {
        let bytes = try await downloadMessageAttachment(message: message, attachment: attachment)
        let name = attachment.name ?? "attachment_\(attachment.id).\(fallbackExtension)"
        return try FileDownload.saveBytes(bytes, basename: name, directory: directory)
    }

    public func syncMediaInfo(relatedVector: String? = nil) async {
        guard role == .phoneLink else { return }
        do {
            let vector = Data((0..<12).map { _ in UInt8.random(in: 0...255) }).base64EncodedString() + ".0"
            let related = relatedVector.map { [$0] } ?? []
            let response = try await legacy("/media/v1", [
                .init("contentType", .string("mediaInfo")),
                .init("relatedCorrelationIds", .strings(related)),
                .init("subcontentTypes", .strings(["mediaInfo"]))
            ], vector: vector, timeout: 60)
            try requireSuccess(response)
            logger.log("Media info sync acknowledged")
        } catch {
            logger.debug("Media info sync skipped or failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func fetchOriginalPhotoData(_ photo: PhonePhoto) async throws -> Data {
        let response = try await legacy("/media/v1", [
            .init("contentType", .string("photos")),
            .init("isuserinitiated", .bool(true)),
            .init("ignoreResponse", .bool(false)),
            .init("transportType", .int32(0)),
            .init("mediaIds", .int64s([photo.id]))
        ], timeout: 120)
        let fields = try MessagingBatch.map(ValueSet.decode(response.body))
        if let direct = Self.extractPhotoOriginal(from: fields, mediaId: photo.id) {
            return direct
        }
        try requireSuccess(response)
        return try await waitForPhotoOriginal(photo.id)
    }

    public func downloadOriginalPhoto(_ photo: PhonePhoto, to directory: URL) async throws -> URL {
        let data = try await fetchOriginalPhotoData(photo)
        let fallbackName = photo.name.isEmpty ? "photo_\(photo.id).jpg" : photo.name
        return try FileDownload.saveBytes(data, basename: fallbackName, directory: directory)
    }

    /// Waits for the phone to push the original in a separate `photos` message. The wait ends on
    /// its own after two minutes, and at once when the caller's task is cancelled.
    private func waitForPhotoOriginal(_ id: Int64, timeout: Duration = .seconds(120)) async throws -> Data {
        let token = UUID()
        let expiry = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.failPhotoOriginal(id, token: token, error: RelayError.timedOut)
        }
        defer { expiry.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !closed else { continuation.resume(throwing: RelayError.disconnected); return }
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                pendingPhotoOriginals[id]?.continuation.resume(throwing: RelayError.rejected)
                pendingPhotoOriginals[id] = (token, continuation)
            }
        } onCancel: {
            Task { await self.failPhotoOriginal(id, token: token, error: CancellationError()) }
        }
    }

    private func failPhotoOriginal(_ id: Int64, token: UUID, error: any Error) {
        guard pendingPhotoOriginals[id]?.token == token else { return }
        pendingPhotoOriginals.removeValue(forKey: id)?.continuation.resume(throwing: error)
    }

    package nonisolated static func cursorsAreUpToDate(saved: [MessagingKind: Int64], expected: [MessagingKind: Int64]) -> Bool {
        guard !saved.isEmpty else { return false }
        let advertised = expected.filter { $0.value != -1 }
        guard !advertised.isEmpty else { return false }
        return advertised.allSatisfy { saved[$0.key] == $0.value }
    }

    public func reportMissingMessaging() async {
        guard !messagingComplete, awaitingMessaging else { return }
        if receivedMessaging {
            await event(.debugEvent(PLL10n.string("phone.messaging.waitingRemaining", fallback: "Waiting for remaining messages from your phone.")))
        } else if !messaging.current.isEmpty {
            awaitingMessaging = false
            messagingComplete = true
            logger.log("No incremental messaging batch received after cursor resume")
            await event(.messagingSyncFinished(nil))
        } else {
            awaitingMessaging = false
            logger.log("No messaging metadata or batch received")
            await event(.messagingSyncFinished(PLL10n.string("phone.messaging.noResponse", fallback: "No message history response has arrived from your phone yet.")))
        }
    }

    public func refreshNotifications() async throws {
        guard role == .phoneLink else { return }
        try Task.checkCancellation()
        guard !closed else { throw RelayError.disconnected }
        if let pending = notificationRefreshTask {
            try await pending.value
            try Task.checkCancellation()
            return
        }
        let task = Task { try await performNotificationRefresh() }
        notificationRefreshTask = task
        defer { notificationRefreshTask = nil }
        try await task.value
        try Task.checkCancellation()
    }

    private func performNotificationRefresh() async throws {
        guard nanoReady, let nanoSession, await nanoSession.isReady else {
            try await requestNotificationRefresh(using: nil)
            return
        }
        let preferRelay = refreshNotificationsOverRelay
        do {
            try await requestNotificationRefresh(using: preferRelay ? nil : nanoSession)
        } catch where Self.isTransportInterruption(error) {
            try await requestNotificationRefresh(using: preferRelay ? nanoSession : nil)
            refreshNotificationsOverRelay = !preferRelay
            logger.notice("Notification refresh recovered over \(preferRelay ? "Nano" : "RelayHub", privacy: .public)")
        }
    }

    private func requestNotificationRefresh(using nano: NanoUdpSession?) async throws {
        try Task.checkCancellation()
        guard !closed else { throw RelayError.disconnected }
        let existing = Array(notifications.values)
        let keys = existing.map(\.id)
        let postTimes = existing.map { Int64(($0.rawPostTime.timeIntervalSince1970 * 1000).rounded()) }
        let body = try legacyBody([
            .init("contentType", .string("notifications")),
            .init("operation", .int32(3)),
            .init("notificationKeysCount", .int32(Int32(keys.count))),
            .init("notificationKeys", .strings(keys)),
            .init("postTimes", .int64s(postTimes)),
            .init("isuserinitiated", .bool(true)),
            .init("ignoreResponse", .bool(false)),
            .init("transportType", .int32(0))
        ])
        let response: DCGMessage
        if let nano {
            response = try await nano.request(route: "/notifications", body: body, legacy: true)
        } else {
            response = try await relay.requestMessage(route: "/notifications", body: body, legacy: true)
        }
        try Task.checkCancellation()
        try requireSuccess(response)
    }

    public func syncPhoneApps() async {
        guard role == .phoneLink, !closed else { return }
        if let existing = phoneAppsTask {
            await existing.value
            if !closed, let pendingSeq = advertisedPhoneAppsCursor, pendingSeq > phoneApps.cursor {
                await syncPhoneApps()
            }
            return
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performPhoneAppsSync()
        }
        phoneAppsTask = task
        await task.value
        if phoneAppsTask == task { phoneAppsTask = nil }
        if !closed, let pendingSeq = advertisedPhoneAppsCursor, pendingSeq > phoneApps.cursor {
            await syncPhoneApps()
        }
    }

    private func performPhoneAppsSync() async {
        guard !closed else { return }
        let startCursor = phoneApps.cursor
        let timeout = startCursor < 0 ? 120 : 60
        do {
            let body = try await drmData("/phoneapps?since=\(startCursor)", resource: 4, request: 1,
                                         payload: Data(), timeout: timeout)
            guard !closed else { return }
            let parsed = try PhoneAppsWire.decodeResponse(body)
            var candidate = phoneApps
            let outcome = try candidate.apply(parsed)
            switch outcome {
            case let .applied(upserts, deletes):
                try phoneAppsStore?.save(candidate)
                phoneApps = candidate
                logger.log("PhoneApps sync applied: cursor=\(candidate.cursor, privacy: .public), upserts=\(upserts, privacy: .public), deletes=\(deletes, privacy: .public), apps=\(candidate.byPackage.count, privacy: .public)")
                await event(.appIconsSnapshot(candidate.byPackage))
            case .unchanged:
                logger.debug("PhoneApps sync unchanged at cursor=\(startCursor, privacy: .public)")
            case let .nonOK(status):
                logger.notice("PhoneApps sync returned status=\(status, privacy: .public)")
            case .regression:
                logger.warning("PhoneApps sync rejected regression below cursor=\(startCursor, privacy: .public)")
            }
        } catch is CancellationError {
        } catch {
            logger.notice("PhoneApps sync skipped or failed: \(error.localizedDescription, privacy: .public)")
        }
    }


    public func notificationAction(id: String, reply: String?, actionIndex: Int32? = nil) async throws {
        guard let notification = notifications[id] else { throw RelayError.rejected }
        try requireSuccess(await legacy("/notifications",
            Self.notificationActionEntries(notification, reply: reply, actionIndex: actionIndex)))
    }

    package static func notificationActionEntries(_ notification: PhoneNotification, reply: String?,
                                                  actionIndex: Int32? = nil) throws -> [ValueEntry] {
        var entries: [ValueEntry] = [
            .init("contentType", .string("notifications")),
            .init("operation", .int32(reply == nil && actionIndex == nil ? 2 : 5)),
            .init("key", .string(notification.id)), .init("isuserinitiated", .bool(true)), .init("ignoreResponse", .bool(false)),
            .init("transportType", .int32(0))
        ]
        if let reply {
            guard let index = notification.replyActionIndex, !reply.isEmpty else { throw RelayError.rejected }
            entries.append(.init("actionIndex", .int32(index)))
            entries.append(.init("inlineReplyMessage", .string(reply)))
        } else if let actionIndex {
            entries.append(.init("actionIndex", .int32(actionIndex)))
        }
        if reply != nil || actionIndex != nil {
            entries.append(.init("isActionInlineReply", .bool(reply != nil)))
            if !notification.packageName.isEmpty { entries.append(.init("packageName", .string(notification.packageName))) }
            entries.append(.init("importance", .int32(Int32(notification.importance))))
        }
        return entries
    }

    public nonisolated static func isUnconfirmedSend(_ error: any Error) -> Bool {
        isTransportInterruption(error)
    }

    public nonisolated static func isTransportInterruption(_ error: any Error) -> Bool {
        switch error {
        case RelayError.timedOut, RelayError.disconnected, NanoError.timedOut, NanoError.closed, NanoError.socket: true
        default: false
        }
    }

    public nonisolated static func isNanoTrustFailure(_ error: any Error) -> Bool {
        if case NanoError.channelValidation(4, _) = error { return true }
        return false
    }

    public func sendSMS(to: String, body: String, threadId: Int64? = nil, tempId: String = UUID().uuidString) async throws {
        guard !to.isEmpty, !body.isEmpty else { throw WireError.malformed }
        let localId = sendTracker.register(tempId: tempId)
        let rcs = rcsReceiveEnabled
        var entries: [ValueEntry] = [
            .init("contentType", .string("messaging")),
            .init("requestType", .int32(2)),
            .init("id", .int64(localId)),
            .init("tempId", .string(tempId)), .init("subscriptionId", .int32(-1)),
            .init("recipients", .strings([to])), .init("body", .string(body)),
            .init("isuserinitiated", .bool(true)), .init("ignoreResponse", .bool(false)),
            .init("transportType", .int32(0)),
            .init("configuration", .set(messagingConfigurationEntries(rcsReceive: rcs, rcsSend: rcsSendEnabled)))
        ]
        if let threadId, threadId != -1 {
            entries.append(.init("threadId", .int64(threadId)))
        }
        try requireSuccess(await legacy("/chat/v1", entries, headers: ["x-bt-content": "map/sendMessage"]))
    }

    public func markConversationRead(threadId: Int64, timestamp: Date = .now) async throws {
        let time = Int64(timestamp.timeIntervalSince1970 * 1000)
        try requireSuccess(await legacy("/chat/v1", [
            .init("contentType", .string("messaging")),
            .init("requestType", .int32(3)),
            .init("threadId", .int64(threadId)),
            .init("timestamp", .int64(time)),
            .init("isuserinitiated", .bool(true)),
            .init("ignoreResponse", .bool(false)),
            .init("transportType", .int32(0))
        ]))
        if messaging.markThreadRead(threadId) {
            try messagingStore?.save(messaging)
            let snapshot = messaging.snapshot
            await event(.messagingSnapshot(conversations: snapshot.conversations, messages: snapshot.messages,
                                           complete: messagingComplete))
        }
    }

    private func receiveContent(_ data: Data) async throws -> Data? {
        let fields = try MessagingBatch.map(ValueSet.decode(data))
        guard case let .string(kind) = fields["contentType"] else { return nil }
        logger.log("Legacy content received: \(kind, privacy: .public)")
        if kind == "messaging" {
            return try await receiveMessaging(fields, bytes: data.count)
        }
        if kind == "messageAck" {
            return try receiveMessageAck(fields)
        }
        if kind == "mediaInfo" || kind == "thumbnails" || kind == "photos" {
            return try await receiveMediaContent(kind: kind, fields: fields)
        }
        guard kind == "notifications" else { return nil }
        let vector = fields["correlationVector"] ?? .string("")
        let batch: (count: Int, failedCount: Int, snapshot: [PhoneNotification], changes: [NotificationChange])?
        let failureMessage: String?
        do {
            let applied = try Self.applyNotificationBatch(fields, to: &notifications, liveAfter: liveNotificationsAfter)
            batch = applied
            failureMessage = applied.failedCount > 0 ? "Invalid notification item payload" : nil
        } catch {
            batch = nil
            failureMessage = "Mismatched notification arrays"
        }
        if let batch {
            logger.log("Phone notification batch applied: \(batch.count, privacy: .public) rows, \(batch.changes.count, privacy: .public) live changes")
            await event(.snapshot(batch.snapshot))
            for change in batch.changes { await event(change) }
        }
        if let failureMessage {
            logger.error("Phone notification batch rejected")
            return try ValueSet.encode([
                .init("correlationVector", vector), .init("contentType", .string(kind)),
                .init("contractVersion", .double(3.99)),
                .init("itemCount", .int32(Int32(batch?.count ?? 0))),
                .init("result", .int32(1)),
                .init("message", .string(failureMessage))
            ])
        }
        return try ValueSet.encode([.init("correlationVector", vector), .init("contentType", .string(kind)),
            .init("contractVersion", .double(3.99)), .init("itemCount", .int32(Int32(batch?.count ?? 0))),
            .init("result", .int32(0))])
    }

    private nonisolated static func jsonNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private nonisolated static func parseNotificationItem(key: String, payload: String) -> PhoneNotification? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let jsonKey = json["key"] as? String, !jsonKey.isEmpty,
              let packageName = json["packageName"] as? String, !packageName.isEmpty,
              let postTimeMs = jsonNumber(json["postTime"]) else { return nil }

        var effectiveMs = postTimeMs
        if let timestampMs = jsonNumber(json["timestamp"]),
           timestampMs > 0, timestampMs <= 253_402_300_799_000 {
            effectiveMs = timestampMs
        }
        let posted = Date(timeIntervalSince1970: effectiveMs / 1000)
        let importance = jsonNumber(json["importance"]).map(Int.init) ?? 3
        let appName = json["appName"] as? String ?? ""
        var title = json["title"] as? String ?? ""
        let subtitle = json["subtitle"] as? String ?? ""
        var body = json["text"] as? String ?? ""
        let template = json["template"] as? String ?? ""
        var latestPreview: String?

        if template.contains("$BigTextStyle") {
            if let bigTitle = json["bigTitle"] as? String, !bigTitle.isEmpty { title = bigTitle }
            if let bigText = json["bigText"] as? String, !bigText.isEmpty { body = bigText }
        } else if template.contains("$InboxStyle") {
            if let lines = json["textLines"] as? [String], !lines.isEmpty {
                body = lines.joined(separator: "\n")
            }
        } else if template.contains("$MessagingStyle") {
            let senders = json["senderNames"] as? [String] ?? []
            let messages = json["messages"] as? [String] ?? []
            if !messages.isEmpty, senders.count == messages.count {
                let start = max(0, messages.count - 7)
                let formatted = (start..<messages.count).map { idx in
                    let sender = senders[idx]
                    let msg = messages[idx]
                    return sender.isEmpty ? msg : "\(sender): \(msg)"
                }
                body = formatted.joined(separator: "\n")
                // Alerts cut long text from the end, so only the newest message is sure to stay visible.
                latestPreview = formatted.last
            } else if let lines = json["textLines"] as? [String], !lines.isEmpty {
                body = lines.joined(separator: "\n")
            }
        }
        let preview = latestPreview ?? body

        let notificationClass = jsonNumber(json["notificationClass"]).map(Int.init)
        let isReadOnlyGroupMessage = json["isReadOnlyGroupMessage"] as? Bool ?? false
        let flags = jsonNumber(json["flags"]).map(Int.init) ?? 0
        let featureFlags = jsonNumber(json["featureFlags"]).map(Int.init) ?? 0

        let rawActions = json["notificationActions"] as? [Any] ?? []
        var replyIndex: Int32?
        var actions: [PhoneNotification.Action] = []
        var regularCount = 0
        for (idx, raw) in rawActions.enumerated() {
            guard let obj = raw as? [String: Any] else { continue }
            let isInline = obj["isActionInlineReply"] as? Bool ?? false
            let actionIndex = jsonNumber(obj["actionIndex"]).flatMap(Int32.init(exactly:)) ?? Int32(idx)
            let actionName = obj["actionName"] as? String ?? ""
            if isInline {
                if replyIndex == nil {
                    replyIndex = actionIndex
                    actions.append(PhoneNotification.Action(index: actionIndex, name: actionName, isInlineReply: true))
                }
            } else if regularCount < 3 {
                regularCount += 1
                actions.append(PhoneNotification.Action(index: actionIndex, name: actionName, isInlineReply: false))
            }
        }

        let rawPostDate = Date(timeIntervalSince1970: postTimeMs / 1000)
        return PhoneNotification(
            id: key,
            packageName: packageName,
            title: title,
            subtitle: subtitle,
            body: body,
            preview: preview,
            app: appName,
            posted: posted,
            rawPostTime: rawPostDate,
            importance: importance,
            notificationClass: notificationClass,
            isReadOnlyGroupMessage: isReadOnlyGroupMessage,
            flags: flags,
            featureFlags: featureFlags,
            actions: actions,
            replyActionIndex: replyIndex
        )
    }

    package static func applyNotificationBatch(
        _ fields: [String: LegacyValue], to notifications: inout [String: PhoneNotification], liveAfter: Date?
    ) throws -> (count: Int, failedCount: Int, snapshot: [PhoneNotification], changes: [NotificationChange]) {
        guard case let .strings(keys) = fields["notificationKeys"],
              case let .strings(payloads) = fields["notifications"],
              case let .int32s(operations) = fields["operations"],
              keys.count == operations.count, keys.count == payloads.count else { throw WireError.malformed }
        var failedCount = 0
        var changes: [NotificationChange] = []
        for index in keys.indices {
            let key = keys[index]
            let op = operations[index]
            if op == 1 || op == 3 {
                guard let record = parseNotificationItem(key: key, payload: payloads[index]) else {
                    failedCount += 1
                    continue
                }
                let old = notifications.updateValue(record, forKey: key)
                let latestTime = max(record.posted, record.rawPostTime)
                if let old {
                    if liveAfter != nil, old.body != record.body || old.title != record.title {
                        changes.append(.posted(record))
                    }
                } else if (op == 1 || op == 3), let liveAfter, latestTime >= liveAfter {
                    changes.append(.posted(record))
                }
            } else if op == 2 || op == 7 {
                notifications.removeValue(forKey: key)
                // Notification Center can retain a delivery from a previous connection.
                changes.append(.removed(key))
            }
        }
        let snapshot = notifications.values.sorted { ($0.posted, $0.id) > ($1.posted, $1.id) }
        return (keys.count, failedCount, snapshot, changes)
    }

    private func receiveMessageAck(_ fields: [String: LegacyValue]) throws -> Data? {
        let result = try sendTracker.applyMessageAck(fields)
        if let ack = result.ack {
            Task { await event(.messageAck(tempId: ack.tempId, id: ack.id)) }
        }
        return result.response
    }

    private func receiveMessaging(_ fields: [String: LegacyValue], bytes: Int) async throws -> Data? {
        let vector = fields["correlationVector"] ?? .string("")
        var response = [ValueEntry("correlationVector", vector), .init("contentType", .string("messaging")),
                        .init("contractVersion", .double(3.99))]
        receivedMessaging = true
        do {
            let id: String?
            if case let .string(value)? = fields["syncID"], !value.isEmpty, value.utf8.count <= 128 { id = value }
            else { id = nil }
            if fields["metadata"] != nil {
                let key = id ?? ""
                guard pendingMessaging[key] != nil || pendingMessaging.count < 8 else { throw WireError.limitExceeded }
                var pending = MessagingPending()
                pending.cursors = try MessagingBatch(fields).cursors
                let includeRcs = rcsReceiveEnabled || fields["messagingRcsChatIds"] != nil
                    || fields["messagingRcsFileTransferIds"] != nil || fields["messagingRcsConversationIds"] != nil
                var count = 0
                for kind in MessagingKind.activeCases(rcsEnabled: includeRcs) {
                    let prefix = kind.wirePrefix
                    let ids: [Int64]
                    if let value = fields[prefix + "Ids"] {
                        guard case let .int64s(values) = value else { throw WireError.malformed }
                        ids = values
                    } else { ids = [] }
                    var checksumByID: [Int64: Int64] = [:]
                    if let value = fields[prefix + "Checksums"] {
                        guard case let .int64s(values) = value, values.count == ids.count else { throw WireError.malformed }
                        for (row, checksum) in zip(ids, values) { checksumByID[row] = checksum }
                    }
                    let requested = ids.filter { row in
                        guard let checksum = checksumByID[row] else { return true }
                        return messaging.checksums[kind]?[row] != checksum
                    }
                    pending.advertisedChecksums[kind] = checksumByID
                    pending.remaining[kind] = Set(requested)
                    response.append(.init(kind.metadataResponseKey, .int64s(requested)))
                    count += requested.count
                }
                guard let itemCount = Int32(exactly: count) else { throw WireError.limitExceeded }
                response += [.init("messagingMmsPartIds", .int64s([])), .init("itemCount", .int32(itemCount))]
                if count == 0 {
                    try await commitMessaging(pending, removing: key)
                } else {
                    if pendingMessaging[key] == nil { pendingMessaging[key] = pending }
                    messagingComplete = false
                    logger.log("Messaging metadata received: \(itemCount, privacy: .public) requested rows")
                    await event(.messagingPending(Int(itemCount)))
                }
            } else {
                let batch = try MessagingBatch(fields)
                let key: String
                if let id {
                    key = id
                } else if pendingMessaging.count <= 1 {
                    key = pendingMessaging.keys.first ?? ""
                } else {
                    throw WireError.malformed
                }
                var pending = pendingMessaging[key] ?? MessagingPending()
                try pending.append(batch, bytes: bytes)
                if pending.finished {
                    try await commitMessaging(pending, removing: key)
                } else {
                    pendingMessaging[key] = pending
                    let remaining = [MessagingKind.sms, .mms, .rcsChat, .rcsFileTransfer, .conversation, .rcsConversation]
                        .reduce(0) { $0 + (pending.remaining[$1]?.count ?? 0) }
                    logger.log("Messaging sync waiting for \(remaining, privacy: .public) rows")
                }
                try await acknowledgeSends(from: fields)
            }
            response.append(.init("result", .int32(0)))
        } catch {
            if let shape = error as? MessagingBatch.Invalid {
                logger.error("Messaging batch rejected: \(String(describing: shape), privacy: .public)")
            } else {
                logger.error("Messaging batch rejected: \(String(reflecting: type(of: error)), privacy: .public)")
            }
            await event(.debugEvent(PLL10n.string("phone.messaging.saveFailed", fallback: "Could not save synced message data.")))
            response.append(.init("result", .int32(1)))
        }
        return try ValueSet.encode(response)
    }

    private func commitMessaging(_ pending: MessagingPending, removing key: String) async throws {
        var candidate = messaging
        for batch in pending.batches {
            try Self.applyMessagingRows(batch, into: &candidate, advertised: pending.advertisedChecksums)
        }
        if let cursors = pending.cursors {
            candidate.current.merge(cursors) { _, latest in latest }
        }
        try messagingStore?.save(candidate)
        messaging = candidate
        pendingMessaging.removeValue(forKey: key)
        messagingComplete = pendingMessaging.isEmpty
        let snapshot = candidate.snapshot
        logger.log("Messaging sync committed: \(snapshot.conversations.count, privacy: .public) conversations, \(snapshot.messages.count, privacy: .public) messages, \(candidate.current.count, privacy: .public) cursors")
        await event(.messagingSnapshot(conversations: snapshot.conversations, messages: snapshot.messages,
                                       complete: messagingComplete))
    }

    package static func applyMessagingRows(_ batch: MessagingBatch, into state: inout MessagingState,
                                           advertised: [MessagingKind: [Int64: Int64]]) throws {
        let fields = batch.fields
        for (kind, ids) in batch.rows {
            guard case let .set(entries)? = fields[kind.group] else { throw WireError.malformed }
            let columns = try MessagingBatch.map(entries)
            for (index, id) in ids.enumerated() {
                if case let .int32s(actions)? = columns["actions"], actions[index] == 2 {
                    state.checksums[kind]?[id] = nil
                    if kind == .subscription { state.subscriptions[id] = nil }
                } else {
                    if case let .int64s(checksums)? = columns["checksums"] { state.checksums[kind, default: [:]][id] = checksums[index] }
                    else { state.checksums[kind, default: [:]][id] = advertised[kind]?[id] }
                    if kind == .subscription { state.subscriptions[id] = try MessagingBatch.subscriptionRow(columns, index: index) }
                }
            }
        }
        if case let .set(addrEntries)? = fields["canonicalAddresses"] {
            let addrMap = Dictionary(uniqueKeysWithValues: addrEntries.map { ($0.key, $0.value) })
            if case let .strings(ids)? = addrMap["ids"],
               case let .strings(addresses)? = addrMap["addresses"],
               ids.count == addresses.count {
                for i in ids.indices {
                    state.canonicalAddresses[ids[i]] = addresses[i]
                }
            }
        }

        if case let .set(convEntries)? = fields["conversations"] {
            let convMap = Dictionary(uniqueKeysWithValues: convEntries.map { ($0.key, $0.value) })
            if case let .int64s(ids)? = convMap["ids"],
               case let .strings(recipientIds)? = convMap["recipientIds"],
               ids.count == recipientIds.count {
                for i in ids.indices {
                    let cId = ids[i]
                    if case let .int32s(actions)? = convMap["actions"], actions[i] == 2 {
                        state.conversations.removeValue(forKey: cId)
                        continue
                    }
                    let rIds = recipientIds[i].split(separator: " ").map(String.init)
                    let addrs = rIds.compactMap { state.canonicalAddresses[$0] }
                    let existing = state.conversations[cId]
                    state.conversations[cId] = PhoneConversation(
                        id: cId,
                        recipientIds: rIds,
                        addresses: addrs.isEmpty ? (existing?.addresses ?? []) : addrs,
                        latestMessage: existing?.latestMessage,
                        unreadCount: existing?.unreadCount ?? 0
                    )
                }
            }
        }

        if case let .set(smsEntries)? = fields["smsMessages"] {
            let smsMap = Dictionary(uniqueKeysWithValues: smsEntries.map { ($0.key, $0.value) })
            if case let .int64s(messageIds)? = smsMap["messageIds"],
               case let .int64s(threadIds)? = smsMap["threadIds"],
               case let .int64s(dates)? = smsMap["dates"],
               case let .strings(fromAddresses)? = smsMap["fromAddresses"],
               case let .strings(bodies)? = smsMap["bodies"],
               case let .bools(readFlags)? = smsMap["readFlags"],
               messageIds.count == threadIds.count,
               messageIds.count == dates.count,
               messageIds.count == fromAddresses.count,
               messageIds.count == bodies.count,
               messageIds.count == readFlags.count {
                for i in messageIds.indices {
                    let mId = messageIds[i]
                    let tId = threadIds[i]
                    let date = Date(timeIntervalSince1970: Double(dates[i]) / 1000.0)
                    let addr = fromAddresses[i]
                    let body = bodies[i]
                    let isRead = readFlags[i]
                    let isOutgoing: Bool
                    if case let .int32s(mTypes)? = smsMap["messageTypes"], i < mTypes.count {
                        isOutgoing = (mTypes[i] == 2)
                    } else {
                        isOutgoing = false
                    }
                    let msg = PhoneMessage(
                        id: mId,
                        threadId: tId,
                        address: addr,
                        body: body,
                        date: date,
                        isOutgoing: isOutgoing,
                        isRead: isRead
                    )
                    if case let .int32s(actions)? = smsMap["actions"], actions.count == messageIds.count, actions[i] == 2 {
                        state.messages.removeValue(forKey: msg.id)
                    } else {
                        state.messages[msg.id] = msg
                    }
                }
            }
        }

        applyMMS(fields, messages: &state.messages)
        applyRCS(fields, state: &state)
    }

    private func acknowledgeSends(from fields: [String: LegacyValue]) async throws {
        for ack in try sendTracker.applyBatchAcks(fields) {
            await event(.messageAck(tempId: ack.tempId, id: ack.id))
        }
    }

    package static func decodeMMSSubject(_ subject: String, charset: Int32) -> String {
        let encoding: String.Encoding
        switch charset {
        case 106: encoding = .utf8
        case 38:
            let eucKR = CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(eucKR))
        default: return subject
        }

        // Android stores the original MMS subject bytes in an ISO-8859-1 string.
        var bytes = Data()
        for scalar in subject.unicodeScalars {
            guard let byte = UInt8(exactly: scalar.value) else { return subject }
            bytes.append(byte)
        }
        return String(data: bytes, encoding: encoding) ?? subject
    }

    private static func applyMMS(_ fields: [String: LegacyValue], messages: inout [PhoneMessage.ID: PhoneMessage]) {
        var textParts: [Int64: [String]] = [:]
        var attachmentTypes: [Int64: [String]] = [:]
        var attachmentItems: [Int64: [PhoneAttachment]] = [:]
        if case let .set(entries)? = fields["mmsParts"] {
            let parts = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.value) })
            if case let .int64s(messageIDs)? = parts["messageIds"],
               case let .strings(types)? = parts["contentTypes"],
               case let .strings(texts)? = parts["texts"],
               messageIDs.count == types.count, messageIDs.count == texts.count {
                let partIDs: [Int64] = if case let .int64s(v)? = parts["partIds"], v.count == messageIDs.count { v } else { [] }
                let names: [String] = if case let .strings(v)? = parts["names"], v.count == messageIDs.count { v } else { [] }
                let sizes: [Int64] = if case let .int64s(v)? = parts["sizes"], v.count == messageIDs.count { v } else { [] }
                let byteCounts: [Int32] = if case let .int32s(v)? = parts["contentByteSizes"], v.count == messageIDs.count { v } else { [] }
                let contentBytes: Data = if case let .bytes(v)? = parts["contentBytes"] { v } else { Data() }
                var offset = 0
                for index in messageIDs.indices where types[index] == "text/plain" && !texts[index].isEmpty {
                    textParts[messageIDs[index], default: []].append(texts[index])
                }
                for index in messageIDs.indices {
                    var slice: Data?
                    if index < byteCounts.count, byteCounts[index] >= 0 {
                        let count = Int(byteCounts[index])
                        if offset + count <= contentBytes.count {
                            slice = contentBytes.subdata(in: offset ..< offset + count)
                        }
                        offset += count
                    }
                    guard types[index] != "text/plain" && types[index] != "application/smil" else { continue }
                    let msgID = messageIDs[index]
                    attachmentTypes[msgID, default: []].append(types[index])
                    let partID = index < partIDs.count ? partIDs[index] : Int64(index)
                    let name = index < names.count && !names[index].isEmpty ? names[index] : nil
                    let size = index < sizes.count && sizes[index] > 0 ? sizes[index] : (slice.map { Int64($0.count) })
                    attachmentItems[msgID, default: []].append(
                        PhoneAttachment(id: partID, contentType: types[index], name: name, size: size, isRCS: false, data: slice)
                    )
                }
            }
        }

        guard case let .set(entries)? = fields["mmsMessages"] else {
            for (msgID, items) in attachmentItems {
                let key = PhoneMessage.ID(value: msgID, isMMS: true)
                guard let existing = messages[key] else { continue }
                let merged = mergeAttachments(existing: existing.mediaAttachments, incoming: items)
                messages[key] = PhoneMessage(
                    id: existing.id.value, threadId: existing.threadId, address: existing.address,
                    body: existing.body, date: existing.date, isOutgoing: existing.isOutgoing,
                    isRead: existing.isRead, isMMS: true, attachments: merged.map(\.contentType),
                    mediaAttachments: merged, bodyPlaceholder: existing.bodyPlaceholder
                )
            }
            return
        }
        let columns = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.value) })
        guard case let .int64s(ids)? = columns["messageIds"],
              case let .int64s(threads)? = columns["threadIds"],
              case let .int64s(dates)? = columns["dates"],
              case let .strings(subjects)? = columns["subjects"],
              case let .int32s(boxes)? = columns["messageBoxTypes"],
              case let .bools(read)? = columns["readFlags"],
              [threads.count, dates.count, subjects.count, boxes.count, read.count].allSatisfy({ $0 == ids.count }) else {
            logger.warning("MMS batch has mismatched columns")
            return
        }

        let subjectCharsets: [Int32]
        if case let .int32s(charsets)? = columns["subjectCharsets"], charsets.count == ids.count {
            subjectCharsets = charsets
        } else {
            subjectCharsets = []
        }
        var decodedSubjects = 0
        for index in ids.indices {
            let id = PhoneMessage.ID(value: ids[index], isMMS: true)
            if case let .int32s(actions)? = columns["actions"], actions.count == ids.count, actions[index] == 2 {
                messages.removeValue(forKey: id)
                continue
            }
            let address: String
            if case let .strings(addresses)? = columns["fromAddresses"], addresses.count == ids.count {
                address = addresses[index]
            } else {
                address = ""
            }
            let originalSubject = subjects[index]
            let subject = subjectCharsets.isEmpty ? originalSubject : Self.decodeMMSSubject(originalSubject, charset: subjectCharsets[index])
            if subject != originalSubject { decodedSubjects += 1 }
            let text = ([subject] + (textParts[id.value] ?? [])).filter { !$0.isEmpty }.joined(separator: "\n")
            let existing = messages[id]
            let mergedMedia = mergeAttachments(existing: existing?.mediaAttachments ?? [], incoming: attachmentItems[id.value] ?? [])
            let types = !mergedMedia.isEmpty ? mergedMedia.map(\.contentType) : (attachmentTypes[id.value] ?? existing?.attachments ?? [])
            let resolvedBody: String
            let resolvedPlaceholder: PhoneMessage.BodyPlaceholder
            if !text.isEmpty {
                resolvedBody = text
                resolvedPlaceholder = .none
            } else if let existing, existing.bodyPlaceholder == .none, !existing.body.isEmpty {
                resolvedBody = existing.body
                resolvedPlaceholder = .none
            } else {
                resolvedBody = ""
                resolvedPlaceholder = .multimediaMessage
            }
            messages[id] = PhoneMessage(
                id: id.value, threadId: threads[index], address: address,
                body: resolvedBody,
                date: Date(timeIntervalSince1970: Double(dates[index]) / 1000),
                isOutgoing: boxes[index] == 2, isRead: read[index], isMMS: true,
                attachments: types, mediaAttachments: mergedMedia,
                bodyPlaceholder: resolvedPlaceholder
            )
        }
        logger.log("MMS subjects redecoded: \(decodedSubjects, privacy: .public)")
    }

    private static func mergeAttachments(existing: [PhoneAttachment], incoming: [PhoneAttachment]) -> [PhoneAttachment] {
        guard !incoming.isEmpty else { return existing }
        let byID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var result: [PhoneAttachment] = []
        for item in incoming {
            if let old = byID[item.id], item.data == nil, let cached = old.data {
                result.append(PhoneAttachment(id: item.id, contentType: item.contentType,
                                              name: item.name ?? old.name, size: item.size ?? old.size,
                                              isRCS: item.isRCS, data: cached))
            } else {
                result.append(item)
            }
        }
        return result
    }

    private static func decodeReadFlags(_ value: LegacyValue?, count: Int) -> [Bool]? {
        switch value {
        case let .bools(flags)? where flags.count == count:
            return flags
        case let .bytes(bytes)? where bytes.count == count:
            return bytes.map { $0 != 0 }
        default:
            return nil
        }
    }

    private static func applyRCS(_ fields: [String: LegacyValue], state: inout MessagingState) {
        if case let .set(entries)? = fields["rcsConversations"] {
            let cols = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.value) })
            if case let .set(addrEntries)? = cols["canonicalAddresses"] {
                let addrMap = Dictionary(uniqueKeysWithValues: addrEntries.map { ($0.key, $0.value) })
                if case let .strings(ids)? = addrMap["ids"], case let .strings(addrs)? = addrMap["addresses"], ids.count == addrs.count {
                    for i in ids.indices { state.canonicalAddresses[ids[i]] = addrs[i] }
                } else if case let .int64s(ids)? = addrMap["ids"], case let .strings(addrs)? = addrMap["addresses"], ids.count == addrs.count {
                    for i in ids.indices { state.canonicalAddresses[String(ids[i])] = addrs[i] }
                }
            }
            let idsValue = cols["threadIds"] ?? cols["ids"]
            if case let .int64s(ids)? = idsValue,
               case let .strings(recipientIds)? = cols["recipientIds"],
               ids.count == recipientIds.count {
                for i in ids.indices {
                    let tId = ids[i]
                    if case let .int32s(actions)? = cols["actions"], actions.count == ids.count, actions[i] == 2 {
                        state.rcsConversations.removeValue(forKey: tId)
                        continue
                    }
                    let rIds = recipientIds[i].split(separator: " ").map(String.init)
                    let addrs = rIds.compactMap { state.canonicalAddresses[$0] }
                    let existing = state.rcsConversations[tId] ?? state.conversations[tId]
                    state.rcsConversations[tId] = PhoneConversation(
                        id: tId,
                        recipientIds: rIds,
                        addresses: addrs.isEmpty ? (existing?.addresses ?? []) : addrs,
                        latestMessage: existing?.latestMessage,
                        unreadCount: existing?.unreadCount ?? 0
                    )
                }
            }
        }

        if case let .set(entries)? = fields["rcsChats"] {
            let cols = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.value) })
            let bodiesValue = cols["bodyTexts"] ?? cols["bodies"]
            if case let .int64s(messageIds)? = cols["messageIds"],
               case let .int64s(threadIds)? = cols["threadIds"],
               case let .int64s(dates)? = cols["dates"],
               case let .strings(fromAddresses)? = cols["fromAddresses"],
               case let .strings(bodies)? = bodiesValue,
               let readFlags = decodeReadFlags(cols["readFlags"], count: messageIds.count),
               messageIds.count == threadIds.count,
               messageIds.count == dates.count,
               messageIds.count == fromAddresses.count,
               messageIds.count == bodies.count {
                let messageTypes: [Int32] = if case let .int32s(v)? = cols["messageTypes"], v.count == messageIds.count { v } else { [] }
                let recipients: [String] = if case let .strings(v)? = cols["recipients"], v.count == messageIds.count { v } else { [] }
                let actions: [Int32] = if case let .int32s(v)? = cols["actions"], v.count == messageIds.count { v } else { [] }
                for i in messageIds.indices {
                    let key = PhoneMessage.ID(value: messageIds[i], isMMS: false, isRCS: true)
                    if !actions.isEmpty && actions[i] == 2 {
                        state.messages.removeValue(forKey: key)
                        continue
                    }
                    let isOutgoing = !messageTypes.isEmpty && messageTypes[i] == 2
                    var addr = fromAddresses[i]
                    if addr.isEmpty, i < recipients.count {
                        addr = recipients[i].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.first ?? ""
                    }
                    state.messages[key] = PhoneMessage(
                        id: messageIds[i],
                        threadId: threadIds[i],
                        address: addr,
                        body: bodies[i],
                        date: Date(timeIntervalSince1970: Double(dates[i]) / 1000.0),
                        isOutgoing: isOutgoing,
                        isRead: readFlags[i],
                        isMMS: false,
                        isRCS: true
                    )
                }
            }
        }

        if case let .set(entries)? = fields["rcsFileTransfers"] {
            let cols = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0.value) })
            if case let .int64s(messageIds)? = cols["messageIds"],
               case let .int64s(threadIds)? = cols["threadIds"],
               case let .int64s(dates)? = cols["dates"],
               case let .strings(fromAddresses)? = cols["fromAddresses"],
               case let .strings(contentTypes)? = cols["contentTypes"],
               let readFlags = decodeReadFlags(cols["readFlags"], count: messageIds.count),
               messageIds.count == threadIds.count,
               messageIds.count == dates.count,
               messageIds.count == fromAddresses.count,
               messageIds.count == contentTypes.count {
                let messageTypes: [Int32] = if case let .int32s(v)? = cols["messageTypes"], v.count == messageIds.count { v } else { [] }
                let recipients: [String] = if case let .strings(v)? = cols["recipients"], v.count == messageIds.count { v } else { [] }
                let actions: [Int32] = if case let .int32s(v)? = cols["actions"], v.count == messageIds.count { v } else { [] }
                let fileNames: [String] = if case let .strings(v)? = cols["fileNames"], v.count == messageIds.count { v } else { [] }
                let fileSizes: [Int32] = if case let .int32s(v)? = cols["fileSizes"], v.count == messageIds.count { v } else { [] }
                let fileByteCounts: [Int32] = if case let .int32s(v)? = cols["fileByteCounts"], v.count == messageIds.count { v } else { [] }
                let fileBytes: Data = if case let .bytes(v)? = cols["fileBytes"] { v } else { Data() }
                var offset = 0
                for i in messageIds.indices {
                    var slice: Data?
                    if i < fileByteCounts.count, fileByteCounts[i] >= 0 {
                        let count = Int(fileByteCounts[i])
                        if offset + count <= fileBytes.count {
                            slice = fileBytes.subdata(in: offset ..< offset + count)
                        }
                        offset += count
                    }
                    let key = PhoneMessage.ID(value: messageIds[i], isMMS: false, isRCS: true)
                    if !actions.isEmpty && actions[i] == 2 {
                        state.messages.removeValue(forKey: key)
                        continue
                    }
                    let isOutgoing = !messageTypes.isEmpty && messageTypes[i] == 2
                    var addr = fromAddresses[i]
                    if addr.isEmpty, i < recipients.count {
                        addr = recipients[i].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.first ?? ""
                    }
                    let name = i < fileNames.count && !fileNames[i].isEmpty ? fileNames[i] : nil
                    let size = i < fileSizes.count && fileSizes[i] > 0 ? Int64(fileSizes[i]) : slice.map { Int64($0.count) }
                    let incomingAttachment = PhoneAttachment(id: messageIds[i], contentType: contentTypes[i],
                                                             name: name, size: size, isRCS: true, data: slice)
                    let existing = state.messages[key]
                    let merged = mergeAttachments(existing: existing?.mediaAttachments ?? [], incoming: [incomingAttachment])
                    let resolvedBody: String
                    let resolvedPlaceholder: PhoneMessage.BodyPlaceholder
                    if let existing, existing.bodyPlaceholder == .none, !existing.body.isEmpty {
                        resolvedBody = existing.body
                        resolvedPlaceholder = .none
                    } else if let name {
                        resolvedBody = name
                        resolvedPlaceholder = .none
                    } else {
                        resolvedBody = ""
                        resolvedPlaceholder = .rcsAttachment
                    }
                    state.messages[key] = PhoneMessage(
                        id: messageIds[i],
                        threadId: threadIds[i],
                        address: addr,
                        body: resolvedBody,
                        date: Date(timeIntervalSince1970: Double(dates[i]) / 1000.0),
                        isOutgoing: isOutgoing,
                        isRead: readFlags[i],
                        isMMS: false,
                        isRCS: true,
                        attachments: [contentTypes[i]],
                        mediaAttachments: merged,
                        bodyPlaceholder: resolvedPlaceholder
                    )
                }
            }
        }
    }

    private func receiveMediaContent(kind: String, fields: [String: LegacyValue]) async throws -> Data? {
        let vector = fields["correlationVector"] ?? .string("")
        var response: [ValueEntry] = [
            .init("correlationVector", vector),
            .init("contentType", .string(kind)),
            .init("contractVersion", .double(3.99))
        ]
        if kind == "photos" {
            if case let .int64s(ids)? = fields["mediaIds"] {
                for id in ids {
                    if let data = Self.extractPhotoOriginal(from: fields, mediaId: id),
                       let pending = pendingPhotoOriginals.removeValue(forKey: id) {
                        pending.continuation.resume(returning: data)
                    }
                }
            }
            response.append(.init("result", .int32(0)))
            return try ValueSet.encode(response)
        }

        let isMetadata = kind == "mediaInfo"
            && fields["mediaNames"] == nil
            && fields["mediaThumbnails"] == nil
            && fields["mediaSizes"] == nil
        if isMetadata {
            guard case let .int64s(ids)? = fields["mediaIds"] else {
                response.append(.init("result", .int32(1)))
                return try ValueSet.encode(response)
            }
            var checksumByID: [Int64: Int64] = [:]
            if case let .int64s(checksums)? = fields["checksums"], checksums.count == ids.count {
                for (id, checksum) in zip(ids, checksums) { checksumByID[id] = checksum }
            }
            let missing = ids.filter { id in
                guard let existing = photoState.photos[id] else { return true }
                if let checksum = checksumByID[id], existing.checksum != checksum { return true }
                return existing.thumbnailData == nil
            }
            let requested = Array(missing.prefix(25))
            response += [
                .init("itemCount", .int32(Int32(missing.count))),
                .init("mediaIds", .int64s(missing)),
                .init("mediaRequestedIds", .int64s(requested)),
                .init("result", .int32(0))
            ]
            let remaining = Array(missing.dropFirst(25))
            if !remaining.isEmpty {
                Task { [weak self] in await self?.fetchPhotoThumbnails(ids: remaining) }
            }
            return try ValueSet.encode(response)
        }

        let applied = applyMediaBatch(fields)
        response += [
            .init("itemCount", .int32(Int32(applied))),
            .init("result", .int32(0))
        ]
        if applied > 0 {
            schedulePhotoSave()
            await event(.photosSnapshot(photoState.snapshot))
        }
        return try ValueSet.encode(response)
    }

    private func fetchPhotoThumbnails(ids: [Int64]) async {
        for start in stride(from: 0, to: ids.count, by: 25) {
            guard !closed, !Task.isCancelled else { return }
            let chunk = Array(ids[start ..< min(start + 25, ids.count)])
            do {
                let response = try await legacy("/media/v1", [
                    .init("contentType", .string("thumbnails")),
                    .init("isuserinitiated", .bool(false)),
                    .init("ignoreResponse", .bool(false)),
                    .init("transportType", .int32(0)),
                    .init("mediaIds", .int64s(chunk))
                ], timeout: 60)
                if let fields = try? MessagingBatch.map(ValueSet.decode(response.body)) {
                    let applied = applyMediaBatch(fields)
                    if applied > 0 {
                        schedulePhotoSave()
                        await event(.photosSnapshot(photoState.snapshot))
                    }
                }
            } catch {
                logger.debug("Photo thumbnail batch failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func applyMediaBatch(_ fields: [String: LegacyValue]) -> Int {
        guard case let .int64s(ids)? = fields["mediaIds"], !ids.isEmpty else { return 0 }
        let times: [Int64] = if case let .int64s(v)? = fields["mediaTimes"], v.count == ids.count { v } else { [] }
        let takenTimes: [Int64] = if case let .int64s(v)? = fields["mediaTakenTimes"], v.count == ids.count { v } else { [] }
        let names: [String] = if case let .strings(v)? = fields["mediaNames"], v.count == ids.count { v } else { [] }
        let orientations: [String] = if case let .strings(v)? = fields["mediaOrientations"], v.count == ids.count { v } else { [] }
        let mimeTypes: [String] = if case let .strings(v)? = fields["mediaMimeTypes"], v.count == ids.count { v } else { [] }
        let heights: [Int64] = if case let .int64s(v)? = fields["mediaHeights"], v.count == ids.count { v } else { [] }
        let widths: [Int64] = if case let .int64s(v)? = fields["mediaWidths"], v.count == ids.count { v } else { [] }
        let sizes: [Int64] = if case let .int64s(v)? = fields["mediaSizes"], v.count == ids.count { v } else { [] }
        let actions: [Int32] = if case let .int32s(v)? = fields["mediaActions"], v.count == ids.count { v } else { [] }
        let uris: [String] = if case let .strings(v)? = fields["mediaURIs"], v.count == ids.count { v } else { [] }
        let checksums: [Int64] = if case let .int64s(v)? = fields["checksums"], v.count == ids.count { v } else { [] }
        let thumbSizes: [Int64] = if case let .int64s(v)? = fields["mediaThumbnailSizes"], v.count == ids.count { v } else { [] }
        let thumbBytes: Data = if case let .bytes(v)? = fields["mediaThumbnails"] { v } else { Data() }
        var thumbOffset = 0
        for i in ids.indices {
            let id = ids[i]
            var thumbData: Data?
            if i < thumbSizes.count, thumbSizes[i] >= 0 {
                let count = Int(thumbSizes[i])
                if thumbOffset + count <= thumbBytes.count {
                    thumbData = thumbBytes.subdata(in: thumbOffset ..< thumbOffset + count)
                }
                thumbOffset += count
            }
            if !actions.isEmpty && actions[i] == 2 {
                photoState.photos.removeValue(forKey: id)
                continue
            }
            let existing = photoState.photos[id]
            let modifiedMs = i < times.count ? times[i] : 0
            let takenMs = i < takenTimes.count && takenTimes[i] > 0 ? takenTimes[i] : modifiedMs
            let modifiedAt = modifiedMs > 0 ? Date(timeIntervalSince1970: Double(modifiedMs) / 1000.0) : (existing?.modifiedAt ?? .now)
            let takenAt = takenMs > 0 ? Date(timeIntervalSince1970: Double(takenMs) / 1000.0) : modifiedAt
            photoState.photos[id] = PhonePhoto(
                id: id,
                name: i < names.count && !names[i].isEmpty ? names[i] : (existing?.name ?? "photo_\(id).jpg"),
                takenAt: takenAt,
                modifiedAt: modifiedAt,
                size: i < sizes.count ? sizes[i] : (existing?.size ?? 0),
                width: i < widths.count ? Int(widths[i]) : existing?.width,
                height: i < heights.count ? Int(heights[i]) : existing?.height,
                mimeType: i < mimeTypes.count && !mimeTypes[i].isEmpty ? mimeTypes[i] : existing?.mimeType,
                orientation: i < orientations.count && !orientations[i].isEmpty ? orientations[i] : existing?.orientation,
                uri: i < uris.count && !uris[i].isEmpty ? uris[i] : existing?.uri,
                checksum: i < checksums.count ? checksums[i] : existing?.checksum,
                thumbnailData: thumbData ?? existing?.thumbnailData
            )
        }
        if case let .int64(seq)? = fields["sequenceNumber"], seq != -1 {
            photoState.cursor = seq
        }
        return ids.count
    }

    package static func extractPhotoOriginal(from fields: [String: LegacyValue], mediaId: Int64) -> Data? {
        guard case let .int64s(ids)? = fields["mediaIds"],
              case let .int64s(sizes)? = fields["mediaSizes"],
              case let .bytes(content)? = fields["content"],
              ids.count == sizes.count,
              let index = ids.firstIndex(of: mediaId),
              ids.lastIndex(of: mediaId) == index else { return nil }
        var total = 0
        var targetRange: Range<Int>?
        for i in sizes.indices {
            guard sizes[i] >= 0, let len = Int(exactly: sizes[i]) else { return nil }
            guard total <= content.count - len else { return nil }
            if i == index { targetRange = total ..< total + len }
            total += len
        }
        guard total == content.count, let targetRange, !targetRange.isEmpty else { return nil }
        return content.subdata(in: targetRange)
    }
}
