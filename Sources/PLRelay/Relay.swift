import Foundation
import OSLog
import PLAuth
import PLWire

private let logger = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Relay")

public enum RelayError: Error, LocalizedError {
    case disconnected, timedOut, rejected, invalidHandshake, linkToWindowsDisabled, http(Int)

    public var errorDescription: String? {
        switch self {
        case .disconnected:
            PLL10n.string("error.relay.disconnected", fallback: "Disconnected from your phone.")
        case .timedOut:
            PLL10n.string("error.relay.timedOut", fallback: "Your phone took too long to respond.")
        case .rejected:
            PLL10n.string("error.relay.rejected", fallback: "Your phone rejected the request.")
        case .invalidHandshake:
            PLL10n.string("error.relay.invalidHandshake", fallback: "Could not connect to Microsoft's relay service.")
        case .linkToWindowsDisabled:
            PLL10n.string("error.relay.linkToWindowsDisabled", fallback: "Turn on Link to Windows in Quick Settings on your phone, then reconnect.")
        case .http(429):
            PLL10n.string("error.relay.rateLimited", fallback: "Microsoft's connection service is temporarily limiting requests. Try again shortly.")
        case let .http(status):
            PLL10n.format("error.relay.http", fallback: "Microsoft's connection service returned an error (code %@).", String(status))
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

public actor Relay {
    private static let fragmentLimit = 16_384
    private let log = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Relay")
    public typealias Handler = @Sendable (DCGMessage) async throws -> Data?
    private struct Assembly {
        let count: Int
        let type: Int
        var pieces: [Int: Data] = [:]
        var bytes = 0
    }

    private let credentials: SessionCredentials
    private let partner: String
    private let http = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private let localSession = UUID().uuidString
    private let headerOrder = ["_route", "ms-content-type", "x-bt-content", "_requestId", "_originalRequestId", "_rejectionVersion"]
    private let traceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private let spanID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var ping: Task<Void, Never>?
    private var hello = false
    private var connected = false
    private var peer = false
    private var region: String?
    private var invokeCounter = 0
    private var sequence = 0
    private var messageID = 0
    private var invocations: [String: Bool] = [:]
    private var acknowledgements: [Int: Bool] = [:]
    private var responses: [String: DCGMessage] = [:]
    private var waitingInvocations = Set<String>()
    private var waitingAcks = Set<Int>()
    private var waitingResponses = Set<String>()
    private var completed: [String] = []
    private var assemblies: [String: Assembly] = [:]
    private var handlers: [String: Handler] = [:]
    private var contextInbox: [[Proto.Field]] = []
    private var responseFallback: (@Sendable (DCGMessage) async -> Void)?
    private var responseAcknowledged: (@Sendable (DCGMessage, Data) async -> Void)?

    public init(credentials: SessionCredentials) throws {
        guard let partner = credentials.enrollment.partnerID else { throw EnrollmentError.notEnrolled }
        self.credentials = credentials
        self.partner = partner
    }

    public var isOpen: Bool { socket != nil && hello }

    private var trace: MessagePack {
        .map(["TraceId": .string(traceID), "ParentId": .string(spanID), "TraceFlags": .int(1), "TraceState": .map([:])])
    }

    package var headers: [String: String] {
        credentials.profile.dcgAppHeaders.merging([
         "DCG-LogicalDeviceId": credentials.enrollment.dcgLogicalDeviceID, "DCG-PartnerId": partner,
         "DCG-SessionId": localSession, "DCG-RingName": "Production", "DCG-OS": "Windows",
         "DCG-OSVersion": "10.0.26100.0", "AuthorizationPortal": "FirstPartyAppsRepo",
         "DCG-HeartBeatFrequency": "15", "traceparent": "00-\(traceID)-\(spanID)-01"]
        ) { old, _ in old }
    }

    public func handle(_ route: String, handler: @escaping Handler) { handlers[route] = handler }

    public func forwardUnmatchedResponses(to handler: @escaping @Sendable (DCGMessage) async -> Void) {
        responseFallback = handler
    }

    public func onResponseAcknowledged(_ handler: @escaping @Sendable (DCGMessage, Data) async -> Void) {
        responseAcknowledged = handler
    }

    public func negotiateNano() async throws -> Data {
        let traceContext = Proto.encode([.init(1, .bytes(Data(traceID.utf8))),
                                         .init(2, .bytes(Data(spanID.utf8)))])
        contextInbox.removeAll()
        try await sendContext(branch: 1, fields: [.init(2, .bytes(Data(partner.utf8))),
                                                   .init(4, .bytes(traceContext))])
        let ack = try await wait(seconds: 15) { takeContext(branch: 2) }
        guard ack.integer(3) == 1 else { throw RelayError.rejected }
        let connectionID = UUID().uuidString
        let connectionInfo = try JSONSerialization.data(withJSONObject: [
            "connectioninformation": [:], "connectionid": connectionID,
            "connectiontype": 0, "multipleconnections": false
        ])
        try await sendContext(branch: 8, fields: [.init(1, .bytes(connectionInfo)), .init(2, .bytes(traceContext))])
        let setup: Data = try await wait(seconds: 15) {
            while let message = takeContext(branch: 8) {
                guard let data = message.bytes(1),
                      let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      info["connectionid"] as? String == connectionID,
                      info["connectiontype"] as? Int == 0,
                      let setup = info["connectioninformation"] as? [String: Any],
                      let bytes = try? JSONSerialization.data(withJSONObject: setup) else { continue }
                return bytes
            }
            return nil
        }
        return setup
    }

    private func takeContext(branch: Int) -> [Proto.Field]? {
        guard let index = contextInbox.firstIndex(where: { $0.bytes(branch) != nil }),
              let body = contextInbox.remove(at: index).bytes(branch) else { return nil }
        return try? Proto.decode(body)
    }

    private func sendContext(branch: Int, fields: [Proto.Field]) async throws {
        let root = "/Context/Message"
        let route = branch == 1 ? root : root + "/" + credentials.enrollment.deviceID
        let response = try await requestMessage(route: route, body: Proto.encode([.init(branch, .bytes(Proto.encode(fields)))]))
        guard let reply = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
              let status = reply["processStatus"] as? String, status == "Success" || status == "0" else {
            throw RelayError.rejected
        }
    }

    public func connect(wakePeer: Bool = false) async throws {
        guard socket == nil else { throw RelayError.rejected }
        do {
            var config = URLRequest(url: URL(string: "https://dcg.microsoft.com/TransportConfiguration/user/transportconfiguration/SignalR?api-version=1.0.0")!, timeoutInterval: 10)
            for (key, value) in headers { config.setValue(value, forHTTPHeaderField: key) }
            config.setValue("Bearer " + credentials.msaToken, forHTTPHeaderField: "Authorization")
            config.setValue("MSA", forHTTPHeaderField: "Authorization-Type")
            if let (data, _) = try? await http.data(for: config),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let shards = object["assignedShards"] as? [[String: Any]] {
                region = shards.compactMap { $0["region"] as? String }.first
            }
            try Task.checkCancellation()
            let upgrade = try await negotiate()
            let webSocket = http.webSocketTask(with: upgrade)
            webSocket.maximumMessageSize = wireLimit
            socket = webSocket
            webSocket.resume()
            reader = Task { [weak self] in await self?.receive(webSocket) }
            try await webSocket.send(.string(#"{"protocol":"messagepack","version":1}"# + "\u{1e}"))
            _ = try await wait(seconds: 10) { hello ? true : nil }
            ping = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(15))
                        try await self?.send(.array([.int(6)]))
                    } catch { break }
                }
            }
            try await invoke("SendConnectedAsync", [trace, .string(partner), .map([:])])
            log.log("SendConnectedAsync acknowledged (connected=\(self.connected, privacy: .public), peer=\(self.peer, privacy: .public))")
            _ = try await wait(seconds: 10) { connected || peer ? true : nil }
            if wakePeer || !peer {
                log.log("Sending Dispatcher/Wake")
                try await wake()
            }
            _ = try await wait(seconds: 20) { peer ? true : nil }
            log.log("Peer online; sending /SessionValidation")
            let responseBody = try await requestMessage(route: "/SessionValidation", body: Data([0x0a, 3, 1, 2, 3]), timeout: 15)
            let fields = try Proto.decode(responseBody.body)
            let hasValidation = fields.contains(where: {
                $0.number == 1 && ($0.value == .integer(1) || {
                    if case let .bytes(bytes) = $0 { return bytes.contains(1) }
                    return false
                }($0.value))
            })
            guard hasValidation else {
                log.error("/SessionValidation missing capability 1")
                throw RelayError.rejected
            }
            let msgVersion = fields.integer(2) ?? 0
            let nanoVersion = fields.integer(3) ?? 0
            logger.log("Relay session validated: msgVer=\(msgVersion, privacy: .public), nanoVer=\(nanoVersion, privacy: .public)")
        } catch {
            log.error("Relay setup failed: \(String(reflecting: type(of: error)), privacy: .public) \((error as NSError).code, privacy: .public)")
            close()
            throw error
        }
    }

    private func negotiate() async throws -> URLRequest {
        var endpoint = URLComponents(string: "https://dcg.microsoft.com/relayhub/")!
        var token = credentials.dcgToken
        for _ in 0..<5 {
            var negotiation = endpoint
            if !negotiation.path.hasSuffix("/") { negotiation.path += "/" }
            negotiation.path += "negotiate"
            negotiation.queryItems = (negotiation.queryItems ?? []).filter { $0.name != "negotiateVersion" }
                + [.init(name: "negotiateVersion", value: "1")]
            guard let url = negotiation.url else { throw RelayError.invalidHandshake }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "POST"
            applyHubHeaders(to: &request, token: token)
            let (data, response) = try await http.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw RelayError.invalidHandshake }
            guard (200..<300).contains(response.statusCode) else { throw RelayError.http(response.statusCode) }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["error"] == nil else { throw RelayError.invalidHandshake }
            if let redirect = json["url"] as? String {
                let next = try Self.redirectEndpoint(redirect, from: endpoint, replacement: json["accessToken"] as? String)
                endpoint = next
                if let replacement = json["accessToken"] as? String, !replacement.isEmpty { token = replacement }
                continue
            }
            let version = json["negotiateVersion"] as? Int ?? 0
            let connectionID = json[version >= 1 ? "connectionToken" : "connectionId"] as? String
            guard let connectionID, !connectionID.isEmpty else { throw RelayError.invalidHandshake }
            endpoint.scheme = "wss"
            endpoint.queryItems = (endpoint.queryItems ?? []).filter { $0.name != "id" }
                + [.init(name: "id", value: connectionID)]
            guard let url = endpoint.url else { throw RelayError.invalidHandshake }
            var upgrade = URLRequest(url: url, timeoutInterval: 10)
            applyHubHeaders(to: &upgrade, token: token)
            return upgrade
        }
        throw RelayError.invalidHandshake
    }

    package static func redirectEndpoint(_ value: String, from endpoint: URLComponents,
                                         replacement: String?) throws -> URLComponents {
        guard let next = URLComponents(string: value), next.scheme == "https",
              next.user == nil, next.password == nil, next.fragment == nil,
              next.port == nil || next.port == 443, let host = next.host?.lowercased(),
              host == "dcg.microsoft.com" || host.hasSuffix(".service.signalr.net"),
              next.url != nil else { throw RelayError.invalidHandshake }
        if host != endpoint.host?.lowercased(), replacement?.isEmpty != false {
            throw RelayError.invalidHandshake
        }
        return next
    }

    private func applyHubHeaders(to request: inout URLRequest, token: String) {
        if request.url?.host == "dcg.microsoft.com", token == credentials.dcgToken {
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            if let region { request.setValue(region, forHTTPHeaderField: "DCG-HubRegion") }
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    }

    private func wake() async throws {
        var wake = ["DCG-Environment": "Prod", "IgnoreDeviceDisabledStatus": "False", "DCG-RequestNewSession": "True"]
        if let region { wake["DCG-HubRegion"] = region }
        var data = wake
        data["DCG-CryptoWakeJwt"] = try credentials.enrollment.signWake(wake)
        var request = URLRequest(url: URL(string: "https://dcg.microsoft.com/Dispatcher/Wake?api-version=1.5.0")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        for (key, value) in headers where !["DCG-PartnerId", "DCG-HeartBeatFrequency"].contains(key) {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("Bearer " + credentials.dcgToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "collapseKey": "YPPWake", "deviceId": partner, "ttl": 20, "priority": "high", "data": data
        ])
        let (body, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw RelayError.invalidHandshake }
        try Self.validateWakeResponse(status: response.statusCode, body: body)
    }

    package static func validateWakeResponse(status: Int, body: Data) throws {
        if (200..<300).contains(status) { return }
        if status == 403,
           let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let error = payload["error"] as? [String: Any],
           error["code"] as? String == "LTWOff" {
            throw RelayError.linkToWindowsDisabled
        }
        throw RelayError.http(status)
    }

    private func wait<T>(seconds: Int, _ read: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(seconds)
        while clock.now < deadline {
            try Task.checkCancellation()
            guard socket != nil else { throw RelayError.disconnected }
            if let value = read() { return value }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RelayError.timedOut
    }

    private func send(_ value: MessagePack) async throws {
        guard let socket else { throw RelayError.disconnected }
        try await socket.send(.data(value.hubFrame()))
    }

    private func invoke(_ target: String, _ args: [MessagePack]) async throws {
        invokeCounter += 1
        let id = String(invokeCounter)
        waitingInvocations.insert(id)
        defer { waitingInvocations.remove(id); invocations[id] = nil }
        try await send(.array([.int(1), .map([:]), .string(id), .string(target), .array(args), .array([])]))
        guard try await wait(seconds: 10, { invocations[id] }) else {
            log.error("SignalR invocation rejected: \(target, privacy: .public)")
            throw RelayError.rejected
        }
    }

    private func receive(_ task: URLSessionWebSocketTask) async {
        do {
            while !Task.isCancelled {
                let data: Data
                switch try await task.receive() {
                case let .data(value): data = value
                case let .string(value): data = Data(value.utf8)
                @unknown default: throw RelayError.invalidHandshake
                }
                guard socket === task else { return }
                var frames = data
                if !hello {
                    guard let separator = frames.firstIndex(of: 0x1e),
                          let result = try JSONSerialization.jsonObject(with: frames.prefix(upTo: separator)) as? [String: Any],
                          result["error"] == nil else { throw RelayError.invalidHandshake }
                    frames = Data(frames.dropFirst(separator + 1))
                    hello = true
                }
                for frame in try MessagePack.hubFrames(frames) { try await route(frame) }
            }
        } catch {
            if socket === task {
                let wire = (error as? WireError).map { String(describing: $0) } ?? "-"
                log.error("Relay receive failed: hello=\(self.hello, privacy: .public) close=\(task.closeCode.rawValue, privacy: .public) \((error as NSError).domain, privacy: .public)/\((error as NSError).code, privacy: .public) wire=\(wire, privacy: .public)")
                close()
            }
        }
    }

    private func isPartner(_ sender: String?) -> Bool {
        sender == partner || sender == partner + ".Prod"
    }

    private func route(_ frame: MessagePack) async throws {
        guard let values = frame.array, let type = values.first?.int else { throw WireError.malformed }
        switch type {
        case 3:
            guard values.count >= 4, let id = values[2].string, waitingInvocations.contains(id) else { return }
            if values[3].int == 1 {
                let errBytes = values.count >= 5 ? (values[4].string?.utf8.count ?? 0) : 0
                log.error("SignalR completion error for id=\(id, privacy: .public), errorBytes=\(errBytes, privacy: .public)")
            }
            invocations[id] = values[3].int == 2 || values[3].int == 3
        case 7: throw RelayError.disconnected
        case 1:
            guard values.count >= 5, let method = values[3].string, let args = values[4].array else { return }
            switch method {
            case "OnConnected":
                connected = true
                region = args.first?["RegionName"]?.string ?? region
                if args.first?["Partners"]?.array?.contains(where: { isPartner($0["DeviceId"]?.string) }) == true { peer = true }
            case "OnPartnerConnected":
                if isPartner(args.first?.string) { peer = true }
            case "OnPartnerDisconnected":
                if isPartner(args.first?.string) {
                    peer = false
                    log.notice("Partner disconnected from RelayHub")
                }
            case "OnReceiveMessage", "OnReceiveSessionBasedMessage":
                guard args.count >= 3, isPartner(args[0].string) else { return }
                peer = true
                try await accept(args[2], trace: args[1])
            default: break
            }
        default: break
        }
    }

    private func accept(_ packet: MessagePack, trace remoteTrace: MessagePack) async throws {
        guard packet["Type"]?.string == "ms-dcg", let p = packet["Properties"], p["Version"]?.int == 1,
              let session = p["SessionId"]?.string, !session.isEmpty, session.utf8.count <= 128,
              let seq = p["SequenceNumber"]?.int, (0...Int(Int32.max)).contains(seq) else { return }
        if p["Type"]?.int == 1 {
            if session == localSession, waitingAcks.contains(seq), case let .bool(ok) = p["Success"] {
                acknowledgements[seq] = ok
            }
            return
        }
        guard p["Type"]?.int == 2, let id = p["MessageId"]?.int, id >= 0,
              let index = p["FragmentId"]?.int, let count = p["FragmentCount"]?.int,
              count > 0, (1...count).contains(index),
              let type = p["MessageType"]?.int, type == 0 || type == 1,
              case let .bytes(raw) = packet["Raw"], !raw.isEmpty else { return }
        if raw.count > 32_768 {
            log.log("Received large relay fragment: \(raw.count, privacy: .public) bytes")
        }
        guard count <= Self.fragmentLimit else {
            log.warning("Relay fragment count exceeds limit: \(count, privacy: .public)")
            return
        }
        let key = session + ":" + String(id)
        let trace = remoteTrace["TraceId"]?.string == nil ? self.trace : remoteTrace
        let ack = envelope(["Version": .int(1), "Type": .int(1), "SessionId": .string(session),
                            "SequenceNumber": .int(Int64(seq)), "Success": .bool(true), "ErrorNo": .int(0)], raw: .null)
        if !completed.contains(key) {
            guard assemblies[key] != nil || assemblies.count < 64 else { throw WireError.limitExceeded }
            var assembly = assemblies[key] ?? Assembly(count: count, type: type)
            guard assembly.count == count, assembly.type == type else { throw WireError.malformed }
            if let prior = assembly.pieces[index] {
                guard prior == raw else { throw WireError.malformed }
            } else {
                guard assembly.bytes <= wireLimit - raw.count else {
                    assemblies[key] = nil
                    log.warning("Relay message exceeds assembly byte limit")
                    return
                }
                assembly.pieces[index] = raw
                assembly.bytes += raw.count
            }
            if assembly.pieces.count == count {
                assemblies[key] = nil
                completed.append(key)
                if completed.count > 256 { completed.removeFirst() }
                if count > 64 {
                    log.log("Assembled large relay message: \(count, privacy: .public) fragments")
                }
                var data = Data(capacity: assembly.bytes)
                for index in 1...count {
                    guard let piece = assembly.pieces[index] else { throw WireError.malformed }
                    data.append(piece)
                }
                let message = try DCGMessage.decode(data, allowUnderreportedHeaderSize: true)
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.invoke("SendMessageAsync", [trace, .string(self.partner), ack])
                        try await self.deliver(message, type: type)
                    } catch { await self.close() }
                }
                return
            }
            assemblies[key] = assembly
        }
        Task { [weak self] in
            guard let self else { return }
            do { try await self.invoke("SendMessageAsync", [trace, .string(self.partner), ack]) }
            catch { await self.close() }
        }
    }

    private func deliver(_ message: DCGMessage, type: Int) async throws {
        let route = message.headers["_route"]
        logger.log("deliver route: \(route ?? "none", privacy: .public)")
        if route == "/internal/response", let id = message.headers["_originalRequestId"] {
            if waitingResponses.contains(id) { responses[id] = message }
            else { await responseFallback?(message) }
            return
        }
        if route == "/DeviceResourceManager" {
            log.log("RelayHub received /DeviceResourceManager (\(message.body.count, privacy: .public) bytes, hasRequestID=\(message.headers["_requestId"] != nil, privacy: .public))")
        }
        guard let id = message.headers["_requestId"], let route else { return }
        let body: Data?
        let contextRoute = route == "/Context/Message" || route == "/Context/Message/" + partner
        if contextRoute {
            let fields = try Proto.decode(message.body)
            if route == "/Context/Message", fields.bytes(1) == nil { return }
            if contextInbox.count < 64 { contextInbox.append(fields) }
            body = Data(#"{"processStatus":"Success"}"#.utf8)
        } else if route == "/SessionValidation" { body = Data([0x0a, 2, 1, 2, 0x10, 0x0e]) }
        else if let h = handlers[route] { body = try await h(message) }
        else {
            log.warning("Unhandled route from peer: \(route, privacy: .public)")
            body = nil
        }
        if let body {
            let response = DCGMessage(headers: ["_route": "/internal/response", "_originalRequestId": id,
                "ms-content-type": contextRoute || route == "/Context/Publish" ? "text/json" : "application/x-binary",
                "_rejectionVersion": "1"], body: body)
            do {
                try await transfer(response, type: type)
                if route == "/DeviceResourceManager" || route == "/Context/Publish" { await responseAcknowledged?(message, body) }
                if route == "/legacy/phonecontent" {
                    log.log("Legacy content response acknowledged (\(body.count, privacy: .public) bytes)")
                }
            } catch {
                log.warning("Peer response delivery failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
    }

    private func envelope(_ properties: [String: MessagePack], raw: MessagePack) -> MessagePack {
        .map(["Properties": .map(properties), "Type": .string("ms-dcg"), "Raw": raw])
    }

    private func transfer(_ message: DCGMessage, type: Int) async throws {
        let ordered = headerOrder.filter { message.headers[$0] != nil }
            + message.headers.keys.filter { !headerOrder.contains($0) }.sorted()
        let raw = message.encode(headerOrder: ordered)
        let count = (raw.count + 1023) / 1024
        guard raw.count <= wireLimit, count <= Self.fragmentLimit,
              sequence <= Int(Int32.max) - count, messageID < Int32.max else { throw WireError.limitExceeded }
        messageID += 1
        let id = messageID
        for index in 0..<count {
            sequence += 1
            let seq = sequence
            waitingAcks.insert(seq)
            defer { waitingAcks.remove(seq); acknowledgements[seq] = nil }
            let packet = envelope(["Version": .int(1), "Type": .int(2), "SessionId": .string(localSession),
                "SequenceNumber": .int(Int64(seq)), "MessageId": .int(Int64(id)), "MessageType": .int(Int64(type)),
                "FragmentId": .int(Int64(index + 1)), "FragmentCount": .int(Int64(count))],
                raw: .bytes(raw.subdata(in: index * 1024 ..< min(raw.count, (index + 1) * 1024))))
            try await invoke("SendMessageAsync", [trace, .string(partner), packet])
            guard try await wait(seconds: 10, { acknowledgements[seq] }) else {
                log.error("Peer ms-dcg ack rejected for seq=\(seq, privacy: .public)")
                throw RelayError.rejected
            }
        }
    }

    public func requestMessage(route: String, body: Data, legacy: Bool = false, timeout: Int = 10,
                               headers: [String: String] = [:]) async throws -> DCGMessage {
        let id = UUID().uuidString
        waitingResponses.insert(id)
        defer { waitingResponses.remove(id); responses[id] = nil }
        try await sendRequest(id: id, route: route, body: body, legacy: legacy, headers: headers)
        return try await wait(seconds: timeout) { responses[id] }
    }

    public func publishContext(_ body: Data) async throws {
        try await sendRequest(id: UUID().uuidString, route: "/Context/Publish", body: body, legacy: false)
    }

    private func sendRequest(id: String, route: String, body: Data, legacy: Bool, headers: [String: String] = [:]) async throws {
        var allHeaders = ["_route": route, "_requestId": id,
            "ms-content-type": "application/x-binary", "_rejectionVersion": "1"]
        for (key, value) in headers { allHeaders[key] = value }
        let message = DCGMessage(headers: allHeaders, body: body)
        try await transfer(message, type: legacy ? 0 : 1)
    }

    public func close() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        reader?.cancel()
        ping?.cancel()
        reader = nil
        ping = nil
        hello = false
        connected = false
        peer = false
        assemblies.removeAll()
        completed.removeAll()
        contextInbox.removeAll()
        responseFallback = nil
        responseAcknowledged = nil
    }
}
