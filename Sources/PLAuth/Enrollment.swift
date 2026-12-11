import Foundation
import CryptoKit
import OSLog
import PLWire
import Security

private let authLog = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Auth")

public enum EnrollmentError: Error, LocalizedError {
    case invalidResponse, expired, alreadyEnrolled, notEnrolled, unlinkUnconfirmed, deviceInfoAuthorizationRejected
    case deviceInfoAuthorizationExpired
    case http(Int), keychain(OSStatus), oauth(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            PLL10n.string("error.enrollment.invalidResponse", fallback: "Could not process the server response.")
        case .expired:
            PLL10n.string("error.enrollment.expired", fallback: "Approval timed out.")
        case .alreadyEnrolled:
            PLL10n.string("error.enrollment.alreadyEnrolled", fallback: "A saved device registration already exists.")
        case .notEnrolled:
            PLL10n.string("error.enrollment.notEnrolled", fallback: "No registered device found.")
        case .unlinkUnconfirmed:
            PLL10n.string("error.enrollment.unlinkUnconfirmed", fallback: "The server did not confirm unlinking this device.")
        case .deviceInfoAuthorizationRejected:
            PLL10n.string("error.enrollment.deviceInfoAuthorizationRejected", fallback: "Microsoft did not approve updating the existing device information.")
        case .deviceInfoAuthorizationExpired:
            PLL10n.string("error.enrollment.deviceInfoAuthorizationExpired", fallback: "Paused updating device information to keep file-sharing registration intact. Refresh Microsoft device authentication.")
        case let .http(status):
            PLL10n.format("error.enrollment.http", fallback: "Server request failed (HTTP %@).", String(status))
        case let .keychain(status):
            PLL10n.format("error.enrollment.keychain", fallback: "Keychain error (%@).", String(status))
        case let .oauth(code):
            PLL10n.format("error.enrollment.oauth", fallback: "Microsoft sign-in failed (%@).", code)
        }
    }
}

public enum RegistrationProfile: String, Sendable {
    case phoneLink = "PL"
    case crossDevice = "WEA"

    public var clientID: String {
        switch self {
        case .phoneLink: "8cf55838-e496-42c5-829b-f8d6945288f3"
        case .crossDevice: "ca3b40e4-3001-4842-8f21-49c0045404f8"
        }
    }

    public var appID: String {
        switch self {
        case .phoneLink: "Microsoft.YourPhone_8wekyb3d8bbwe"
        case .crossDevice: "MicrosoftWindows.CrossDevice_cw5n1h2txyewy"
        }
    }

    public var appVersion: String {
        switch self {
        case .phoneLink: "1.26101.115.0"
        case .crossDevice: "1.26101.77.0"
        }
    }

    public var clientType: String { rawValue }
    public static let defaultDisplayName = "PhoneLinkMac"
    public var displayName: String { Self.defaultDisplayName }

    public var capabilities: [String] {
        switch self {
        case .phoneLink:
            ["CLIPBOARD", "HOTSPOT", "DEVICE_STATUS", "UNLINKABLE_V1", "UNLINKABLE_V2", "REMOTE_CONTROL", "FILE_TRANSFER"]
        case .crossDevice:
            ["DEVICE_STATUS", "UNLINKABLE_V1", "FILE_TRANSFER", "FILE_TRANSFER_ONEDRIVE",
             "FILE_TRANSFER_ONEDRIVE_WNS_PUSH", "CLIPBOARD", "REMOTE_CONTROL", "HOTSPOT"]
        }
    }

    public var keychainService: String {
        switch self {
        case .phoneLink: "dev.seokjong.PhoneLinkMac.enrollment"
        case .crossDevice: "dev.seokjong.PhoneLinkMac.enrollment.crossdevice"
        }
    }

    package var dcgAppHeaders: [String: String] { ["DCG-AppId": appID, "DCG-AppVersion": appVersion] }

    package func metadata(displayName: String = Self.defaultDisplayName) -> [String: Any] {
        ["displayName": displayName, "clientType": clientType, "clientVersion": appVersion,
         "manufacture": "Unknown", "modelName": "Unknown", "modelVersion": "Unknown", "osName": "Windows",
         "osVersion": "10.0.26100.0", "isEnabled": true, "capabilities": capabilities]
    }
}

package struct DeviceInfoAuthorization: Codable, Sendable {
    let token: String
    let expiresAt: Date
}

public struct Enrollment: Codable, Sendable {
    public let deviceID: String
    let logicalDeviceID: String?
    package var dcgLogicalDeviceID: String { logicalDeviceID ?? deviceID }
    let identityKey: Data
    let certificate: Data
    package var refreshToken: String
    public var partnerID: String?
    var trustKey: Data?
    var accountCertificate: String?
    var dcgToken: String?
    var dcgTokenExpiresAt: Date?
    var lastSetDeviceInfoAt: Date?
    var syncedAppVersion: String?
    var syncedDisplayName: String?
    var deviceInfoAuthorizationRejected: Bool?
    var deviceInfoAuthorization: DeviceInfoAuthorization?
    package var oauthClientID: String?
    public var isActive: Bool { partnerID != nil && accountCertificate != nil }
    public var needsDeviceInfoReRegistration: Bool { deviceInfoAuthorizationRejected == true }

    package var messagingStorageKey: SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: identityKey),
            salt: Data(deviceID.utf8), info: Data("PhoneLinkMac messaging cache v1".utf8), outputByteCount: 32)
    }

    package init(deviceID: String, identityKey: Data, certificate: Data, refreshToken: String,
                 logicalDeviceID: String? = nil, oauthClientID: String? = nil) {
        self.deviceID = deviceID
        self.identityKey = identityKey
        self.certificate = certificate
        self.refreshToken = refreshToken
        self.logicalDeviceID = logicalDeviceID
        self.oauthClientID = oauthClientID
    }

    public func signWake(_ claims: [String: String], now: Date = .now) throws -> String {
        guard let trustKey else { throw EnrollmentError.notEnrolled }
        let time = Int64(now.timeIntervalSince1970)
        let data = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        return try Certificate.jwt([
            "Data": String(decoding: data, as: UTF8.self), "SourceId": deviceID, "Scope": "wake",
            "iat": time, "nbf": time - 43200, "exp": time + 43200, "iss": "trust_" + deviceID
        ], key: P384.Signing.PrivateKey(rawRepresentation: trustKey))
    }
}

public struct KeychainEnrollment: Sendable {
    package let service: String
    package static let account = "registration"
    private let useDataProtection: Bool

    public init(profile: RegistrationProfile = .phoneLink, useDataProtection: Bool = false) {
        self.init(service: profile.keychainService, useDataProtection: useDataProtection)
    }

    public init(service: String, useDataProtection: Bool = false) {
        self.service = service
        self.useDataProtection = useDataProtection
    }

    private func query(dataProtection: Bool) -> [String: Any] {
        var request: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: service,
                                      kSecAttrAccount as String: Self.account]
        if dataProtection { request[kSecUseDataProtectionKeychain as String] = true }
        return request
    }

    public func load() throws -> Enrollment? {
        let decoder = JSONDecoder()
        if let data = try read(dataProtection: useDataProtection) {
            return try decoder.decode(Enrollment.self, from: data)
        }
        guard useDataProtection, let legacy = try read(dataProtection: false) else { return nil }
        let enrollment = try decoder.decode(Enrollment.self, from: legacy)
        let status = add(legacy, dataProtection: true)
        if status == errSecDuplicateItem, let migrated = try read(dataProtection: true) {
            return try decoder.decode(Enrollment.self, from: migrated)
        }
        guard status == errSecSuccess else { throw EnrollmentError.keychain(status) }
        return enrollment
    }

    private func read(dataProtection: Bool) throws -> Data? {
        var request = query(dataProtection: dataProtection)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw EnrollmentError.keychain(status) }
        return data
    }

    package func save(_ enrollment: Enrollment) throws {
        let data = try JSONEncoder().encode(enrollment)
        let request = query(dataProtection: useDataProtection)
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = add(data, dataProtection: useDataProtection)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
            }
        }
        guard status == errSecSuccess else { throw EnrollmentError.keychain(status) }
    }

    private func add(_ data: Data, dataProtection: Bool) -> OSStatus {
        var attributes = query(dataProtection: dataProtection)
        attributes[kSecValueData as String] = data
        if dataProtection {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    package func remove() throws {
        // Remove the migration source first so it cannot be imported again after unlinking.
        try remove(dataProtection: false)
        if useDataProtection { try remove(dataProtection: true) }
    }

    private func remove(dataProtection: Bool) throws {
        let status = SecItemDelete(query(dataProtection: dataProtection) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw EnrollmentError.keychain(status) }
    }
}

package enum Certificate {
    static func der(_ tag: UInt8, _ body: Data) -> Data {
        let size = body.count
        let length = size < 128 ? [UInt8(size)] : size < 256
            ? [0x81, UInt8(size)] : [0x82, UInt8(size >> 8), UInt8(truncatingIfNeeded: size)]
        return Data([tag] + length) + body
    }

    static func sequence(_ parts: Data...) -> Data { der(0x30, parts.reduce(into: Data()) { $0.append($1) }) }

    package static func tbs(_ name: String, key: P384.Signing.PublicKey, now: Date, serial: Data) -> Data {
        let algorithm = Data([0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03])
        let dn = sequence(der(0x31, sequence(Data([6, 3, 0x55, 4, 3]), der(12, Data(name.utf8)))))
        let ec = Data([0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                       0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22])
        let extensions = sequence(sequence(Data([6, 3, 0x55, 0x1d, 0x13]), der(4, Data([0x30, 0]))),
                                  sequence(Data([6, 3, 0x55, 0x1d, 0x0f]), der(4, Data([3, 2, 7, 0x80]))))
        func time(_ date: Date) -> Data {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            let generalized = date.timeIntervalSince1970 >= 2_524_608_000
            format.dateFormat = generalized ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
            return der(generalized ? 0x18 : 0x17, Data(format.string(from: date).utf8))
        }
        return sequence(Data([0xa0, 3, 2, 1, 2]), der(2, serial), algorithm, dn,
                        sequence(time(now - 43200), time(now + 365 * 86400)), dn,
                        sequence(ec, der(3, Data([0]) + key.x963Representation)), der(0xa3, extensions))
    }

    package static func make(_ name: String, key: P384.Signing.PrivateKey, now: Date = .now) throws -> Data {
        var serial = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        serial[0] = (serial[0] & 127) | 1
        let body = tbs(name, key: key.publicKey, now: now, serial: serial)
        let algorithm = Data([0x30, 0x0a, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x03])
        return sequence(body, algorithm, der(3, Data([0]) + (try key.signature(for: body).derRepresentation)))
    }

    static func jwt(_ claims: [String: Any], key: P384.Signing.PrivateKey) throws -> String {
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let header = base64URL(Data(#"{"typ":"JWT","alg":"ES384"}"#.utf8))
        let input = header + "." + base64URL(try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]))
        return input + "." + base64URL(try key.signature(for: Data(input.utf8)).rawRepresentation)
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

public struct SessionCredentials: Sendable {
    public let enrollment: Enrollment
    public let msaToken: String
    public let dcgToken: String
    public let profile: RegistrationProfile

    package init(enrollment: Enrollment, msaToken: String, dcgToken: String, profile: RegistrationProfile = .phoneLink) {
        self.enrollment = enrollment
        self.msaToken = msaToken
        self.dcgToken = dcgToken
        self.profile = profile
    }
}

public struct DeviceListEntrySummary: Codable, Sendable, Equatable {
    public let role: String
    public let osName: String?
    public let clientType: String?
    public let isEnabled: Bool?
    public let capabilitiesCount: Int
    public let certificateKeys: [String]
    public let selfSignedCount: Int
    public let selfSignedCNKind: String?
    public let selfSignedValidNow: Bool?
    public let registeredDisplayName: String?
    public let hasDistinguishedDeviceID: Bool?

    public var descriptionText: String {
        let os = osName ?? "-"
        let type = clientType ?? "-"
        let enabled = isEnabled.map { $0 ? "on" : "off" } ?? "-"
        let keys = certificateKeys.isEmpty ? "none" : certificateKeys.joined(separator: "+")
        let cert = selfSignedCNKind.map { "\($0)(\(selfSignedValidNow == true ? "valid" : selfSignedValidNow == false ? "expired" : "unknown"))" } ?? "none"
        let distinguished = hasDistinguishedDeviceID.map { $0 ? "yes" : "no" } ?? "-"
        return "\(role)[os=\(os),type=\(type),en=\(enabled),caps=\(capabilitiesCount),certs=\(keys)(\(selfSignedCount)),leaf=\(cert),dist=\(distinguished)]"
    }
}

public struct AccountDeviceList: Codable, Sendable, Equatable {
    public let partner: PartnerDeviceInfo?
    public let summaries: [DeviceListEntrySummary]
    public let fetchedAt: Date
    public let isCached: Bool
    // A cache prepared before the second registration should not report that registration as "other".
    var ownGroupHash: String?

    public init(partner: PartnerDeviceInfo?, summaries: [DeviceListEntrySummary], fetchedAt: Date = .now, isCached: Bool = false) {
        self.partner = partner
        self.summaries = summaries
        self.fetchedAt = fetchedAt
        self.isCached = isCached
    }
}

/// What the Microsoft device service knows about the paired phone.
public struct PartnerDeviceInfo: Codable, Sendable, Equatable {
    public let name: String
    public let model: String?
    public let manufacturer: String?
    public let osVersion: String?
    /// Names (never values) of the fields the service returned, for diagnostics.
    public let fieldNames: [String]?

    public init(name: String, model: String? = nil, manufacturer: String? = nil, osVersion: String? = nil,
                fieldNames: [String]? = nil) {
        self.name = name
        self.model = model
        self.manufacturer = manufacturer
        self.osVersion = osVersion
        self.fieldNames = fieldNames
    }

    /// Picks the paired phone by partner id, or the only device that is not this Mac.
    package static func parse(_ list: [[String: Any]], partnerID: String, ownID: String) -> Self? {
        parse(list, partnerID: partnerID, ownIDs: [ownID.lowercased()])
    }

    fileprivate static func parse(_ list: [[String: Any]], partnerID: String, ownIDs: Set<String>) -> Self? {
        func key(_ entry: [String: Any]) -> String {
            ((entry["id"] as? String) ?? "").lowercased().split(separator: ".").first.map(String.init) ?? ""
        }
        func clean(_ value: Any?) -> String? {
            guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.lowercased() != "unknown" else { return nil }
            return text
        }
        let others = list.filter { !ownIDs.contains(key($0)) }
        guard let entry = others.first(where: { key($0) == partnerID.lowercased() }) ?? (others.count == 1 ? others[0] : nil)
        else { return nil }
        let model = clean(entry["modelName"])
        let maker = clean(entry["manufacture"]).map { $0.prefix(1).uppercased() + $0.dropFirst() }
        // Without a name the user gave the phone, "Samsung SM-S936N" is the most we can say.
        let fallback = [maker, model].compactMap { $0 }.joined(separator: " ")
        guard let name = ["displayName", "deviceName", "friendlyName", "name"].lazy.compactMap({ clean(entry[$0]) }).first
                ?? (fallback.isEmpty ? nil : fallback) else { return nil }
        return Self(name: name, model: model, manufacturer: maker, osVersion: clean(entry["osVersion"]),
                    fieldNames: entry.keys.sorted())
    }
}

public enum PairingProgress: Sendable {
    case code(URL, String), qr(URL), awaitingPermission, registering
}

public struct PairingHandoff: Sendable {
    public let partnerID: String
    let popKey: String
    let msaToken: String
    let refreshToken: String
    let oauthClientID: String
}

public actor EnrollmentClient {
    public static let clientID = RegistrationProfile.phoneLink.clientID
    public static let appVersion = RegistrationProfile.phoneLink.appVersion
    public static let appID = RegistrationProfile.phoneLink.appID
    public let profile: RegistrationProfile
    static let dcg = "https://dcg.microsoft.com"
    // The logical ID identifies the installation, independently of its DCG signing identities.
    private static let installationLogicalDeviceID: String = {
        let key = "dcgInstallationLogicalDeviceID"
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: key), Data(base64Encoded: saved)?.count == 32 {
            return saved
        }
        let id = Data(SHA256.hash(data: Data(UUID().uuidString.utf8))).base64EncodedString()
        defaults.set(id, forKey: key)
        return id
    }()
    package typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let scope = "https://dcg.microsoft.com/DCG.ReadWrite offline_access"
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private let store: KeychainEnrollment
    private let deviceCacheDirectory: URL?
    private let retryBaseDelay: Duration
    private let transport: HTTPTransport?
    private let displayName: @Sendable () -> String
    private let dcgSessionID = UUID().uuidString
    private let traceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private let spanID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)).lowercased()
    private var operating = false
    private var savedEnrollment: Enrollment?
    private var inFlightDeviceLists: [Set<String>: (id: UUID, task: Task<AccountDeviceList, Error>)] = [:]

    public init(profile: RegistrationProfile = .phoneLink, useDataProtection: Bool = false, store: KeychainEnrollment? = nil,
                displayName: @escaping @Sendable () -> String = { RegistrationProfile.defaultDisplayName }) {
        self.profile = profile
        self.store = store ?? KeychainEnrollment(profile: profile, useDataProtection: useDataProtection)
        self.deviceCacheDirectory = nil
        self.retryBaseDelay = .seconds(2)
        self.transport = nil
        self.displayName = displayName
    }

    package init(profile: RegistrationProfile = .phoneLink, store: KeychainEnrollment? = nil, deviceCacheDirectory: URL? = nil,
                 retryBaseDelay: Duration = .seconds(2), transport: HTTPTransport? = nil,
                 displayName: @escaping @Sendable () -> String = { RegistrationProfile.defaultDisplayName }) {
        self.profile = profile
        self.store = store ?? KeychainEnrollment(profile: profile)
        self.deviceCacheDirectory = deviceCacheDirectory
        self.retryBaseDelay = retryBaseDelay
        self.transport = transport
        self.displayName = displayName
    }

    public func hasActiveEnrollment() throws -> Bool {
        try activeEnrollment() != nil
    }

    public func activeEnrollment() throws -> Enrollment? {
        guard let enrollment = try loadEnrollment(), enrollment.isActive else { return nil }
        return enrollment
    }

    /// Includes an identity saved before pairing completes, so it can also be unlinked.
    public func savedDeviceID() throws -> String? { try loadEnrollment()?.deviceID }

    private func loadEnrollment() throws -> Enrollment? {
        if let savedEnrollment { return savedEnrollment }
        let enrollment = try store.load()
        savedEnrollment = enrollment
        return enrollment
    }

    private func saveEnrollment(_ enrollment: Enrollment) throws {
        try store.save(enrollment)
        savedEnrollment = enrollment
    }

    private func removeEnrollment() throws {
        try store.remove()
        savedEnrollment = nil
    }

    private func perform(_ request: URLRequest) async throws -> (Data, Int, HTTPURLResponse) {
        if let transport {
            let (data, response) = try await transport(request)
            return (data, response.statusCode, response)
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw EnrollmentError.invalidResponse }
        return (data, response.statusCode, response)
    }

    private func oauth(_ endpoint: String, _ form: [String: String], clientID: String? = nil) async throws -> ([String: Any], Int) {
        var parts = URLComponents()
        parts.queryItems = form.merging(["client_id": clientID ?? profile.clientID]) { old, _ in old }
            .sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: URL(string: "https://login.microsoftonline.com/consumers/oauth2/v2.0/" + endpoint)!,
                                 timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data((parts.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, status, _) = try await perform(request)
        return ((try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:], status)
    }

    private func token(_ payload: [String: Any], status: Int, previous: String? = nil) throws -> (String, String) {
        guard (200..<300).contains(status) else {
            let known = ["invalid_grant", "interaction_required", "consent_required", "expired_token",
                         "authorization_declined", "access_denied", "invalid_client", "invalid_scope"]
            let code = payload["error"] as? String ?? ""
            throw EnrollmentError.oauth(known.contains(code) ? code : "HTTP \(status)")
        }
        guard let access = payload["access_token"] as? String, !access.isEmpty,
              let refresh = payload["refresh_token"] as? String ?? previous, !refresh.isEmpty else {
            throw EnrollmentError.invalidResponse
        }
        return (access, refresh)
    }

    private func signIn(progress: @Sendable (PairingProgress) async -> Void) async throws -> (String, String) {
        let (payload, status) = try await oauth("devicecode", ["scope": scope])
        guard (200..<300).contains(status) else { throw EnrollmentError.http(status) }
        let accepted = ["https://www.microsoft.com/link", "https://www.microsoft.com/devicelogin",
                        "https://microsoft.com/devicelogin", "https://login.microsoft.com/device"]
        guard let uri = payload["verification_uri"] as? String, accepted.contains(uri), let url = URL(string: uri),
              let code = payload["user_code"] as? String, code.range(of: "^[A-Z0-9-]{4,16}$", options: [.regularExpression, .caseInsensitive]) != nil,
              let deviceCode = payload["device_code"] as? String, !deviceCode.isEmpty,
              let expiry = payload["expires_in"] as? Int, (1...1800).contains(expiry) else {
            throw EnrollmentError.invalidResponse
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(expiry)
        await progress(.code(url, code))
        var interval = max(1, min(1800, payload["interval"] as? Int ?? 5))
        while clock.now + .seconds(interval) < deadline {
            try await Task.sleep(for: .seconds(interval))
            let (payload, status) = try await oauth("token", [
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code", "device_code": deviceCode
            ])
            if !(200..<300).contains(status) {
                if payload["error"] as? String == "authorization_pending" { continue }
                if payload["error"] as? String == "slow_down" { interval += 5; continue }
            }
            return try token(payload, status: status)
        }
        throw EnrollmentError.expired
    }

    private func dcgCommonHeaders(logicalDeviceID: String?, partnerID: String? = nil) -> [String: String] {
        var headers = profile.dcgAppHeaders.merging([
            "AuthorizationPortal": "FirstPartyAppsRepo",
            "DCG-SessionId": dcgSessionID,
            "DCG-RingName": "Production",
            "DCG-OS": "Windows",
            "DCG-OSVersion": "10.0.26100.0",
            "traceparent": "00-\(traceID)-\(spanID)-01"
        ]) { old, _ in old }
        if let logicalDeviceID, !logicalDeviceID.isEmpty { headers["DCG-LogicalDeviceId"] = logicalDeviceID }
        if let partnerID, !partnerID.isEmpty { headers["DCG-PartnerId"] = partnerID }
        return headers
    }

    private func request(_ path: String, msa: String, method: String = "POST", headers: [String: String] = [:],
                         body: [String: Any]? = nil, timeout: TimeInterval = 15,
                         retryTransient: Bool = false, logicalDeviceID: String? = nil) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: Self.dcg + path)!, timeoutInterval: timeout)
        request.httpMethod = method
        for (key, value) in dcgCommonHeaders(logicalDeviceID: logicalDeviceID) { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("Bearer " + msa, forHTTPHeaderField: "Authorization")
        request.setValue("MSA", forHTTPHeaderField: "Authorization-Type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let maxAttempts = retryTransient ? 3 : 1
        for attempt in 0..<maxAttempts {
            let (bytes, status, response) = try await perform(request)
            if !(200..<300).contains(status) {
                let endpoint = path.split(separator: "?").first.map(String.init) ?? path
                let summary = Self.safeErrorSummary(bytes)
                authLog.error("HTTP \(status, privacy: .public) on \(endpoint, privacy: .public), bodyBytes=\(bytes.count, privacy: .public), detail=\(summary, privacy: .public)")
            }
            if (200..<300).contains(status) {
                return (bytes, status)
            }
            if (status == 429 || status == 503), attempt + 1 < maxAttempts {
                let delay = retryDelay(for: response, attempt: attempt)
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
                continue
            }
            throw EnrollmentError.http(status)
        }
        throw EnrollmentError.invalidResponse
    }

    private func retryDelay(for response: HTTPURLResponse, attempt: Int) -> Duration {
        if let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let seconds = Double(raw), seconds > 0 {
            return .milliseconds(Int(min(15.0, seconds) * 1000))
        }
        guard retryBaseDelay > .zero else { return .zero }
        let factor = 1 << min(attempt, 3)
        return retryBaseDelay * factor
    }

    package static func safeErrorSummary(_ data: Data) -> String {
        guard !data.isEmpty else { return "empty" }
        guard data.count <= 64 * 1024 else { return "oversized" }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "unclassified"
        }
        let nested = json["error"] as? [String: Any]
        let knownCodes: Set<String> = [
            "StrongAuthUnauthorizedRequest", "LTWOff", "InvalidRequest", "Unauthorized", "Forbidden",
            "NotFound", "TooManyRequests", "ServiceUnavailable", "InternalServerError",
            "invalid_request", "invalid_grant", "interaction_required", "consent_required", "access_denied"
        ]
        let code = (nested?["code"] as? String) ?? (json["code"] as? String)
            ?? (json["errorCode"] as? String) ?? (json["error"] as? String)
        guard let code, knownCodes.contains(code) else { return "unclassified" }
        return "code=\(code)"
    }

    private func authenticate(_ action: String, enrollment: Enrollment, msa: String) async throws -> (token: String, expiresAt: Date) {
        let headers = ["UserIdentityToken": msa, "UserIdentityType": "MSA"]
        let (nonceData, _) = try await request("/Auth/GenerateNonce?api-version=1.1.0", msa: msa,
                                              headers: headers, body: ["deviceId": enrollment.deviceID],
                                              logicalDeviceID: enrollment.dcgLogicalDeviceID)
        let nonce = (try JSONSerialization.jsonObject(with: nonceData) as? [String: Any])?["nonce"] as? String
        guard let nonce, !nonce.isEmpty else { throw EnrollmentError.invalidResponse }
        let time = Int64(Date.now.timeIntervalSince1970)
        let key = try P384.Signing.PrivateKey(rawRepresentation: enrollment.identityKey)
        let jwt = try Certificate.jwt(["iss": enrollment.deviceID, "iat": time, "nbf": time - 43200, "exp": time + 43200,
                                       "Nonce": nonce, "Certificate": enrollment.certificate.base64EncodedString()], key: key)
        let (data, _) = try await request("/Auth/" + action + "?api-version=1.1.0", msa: msa, headers: headers,
                                          body: ["certificateJWT": jwt], logicalDeviceID: enrollment.dcgLogicalDeviceID)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["deviceId"] as? String)?.lowercased() == enrollment.deviceID,
              let access = json["accessToken"] as? String, !access.isEmpty else { throw EnrollmentError.invalidResponse }
        let expiresAt: Date
        if let epoch = (json["epochExpirationTime"] as? NSNumber)?.doubleValue, epoch > 0 {
            expiresAt = Date(timeIntervalSince1970: epoch)
        } else {
            expiresAt = Date.now.addingTimeInterval(86_400)
        }
        return (access, expiresAt)
    }

    private func freshSession(_ saved: Enrollment, sharedPrimary: SessionCredentials? = nil) async throws -> SessionCredentials {
        var saved = saved
        let effectiveClientID = saved.oauthClientID ?? profile.clientID
        let msa: String
        var changed = false
        if let sharedPrimary,
           (sharedPrimary.enrollment.oauthClientID ?? sharedPrimary.profile.clientID) == effectiveClientID {
            msa = sharedPrimary.msaToken
            if saved.refreshToken != sharedPrimary.enrollment.refreshToken {
                saved.refreshToken = sharedPrimary.enrollment.refreshToken
                changed = true
            }
        } else {
            let (payload, status) = try await oauth("token", ["grant_type": "refresh_token", "scope": scope,
                                                             "refresh_token": saved.refreshToken],
                                                    clientID: effectiveClientID)
            let (freshMSA, refresh) = try token(payload, status: status, previous: saved.refreshToken)
            msa = freshMSA
            if saved.refreshToken != refresh {
                saved.refreshToken = refresh
                changed = true
            }
        }
        let dcg: String
        if let cached = saved.dcgToken, !cached.isEmpty,
           let expiresAt = saved.dcgTokenExpiresAt, expiresAt.timeIntervalSinceNow > 600 {
            dcg = cached
        } else {
            let auth = try await authenticate("SignIn", enrollment: saved, msa: msa)
            dcg = auth.token
            saved.dcgToken = auth.token
            saved.dcgTokenExpiresAt = auth.expiresAt
            changed = true
        }
        if changed { try saveEnrollment(saved) }
        return SessionCredentials(enrollment: saved, msaToken: msa, dcgToken: dcg, profile: profile)
    }

    public func invalidateDcgToken() throws {
        guard var saved = try loadEnrollment() else { return }
        saved.dcgToken = nil
        saved.dcgTokenExpiresAt = nil
        try saveEnrollment(saved)
    }

    public func resume() async throws -> SessionCredentials {
        try await resume(sharingAuthFrom: nil)
    }

    public func resume(sharingAuthFrom primary: SessionCredentials?) async throws -> SessionCredentials {
        guard !operating, let saved = try loadEnrollment(), saved.isActive else { throw EnrollmentError.notEnrolled }
        operating = true
        defer { operating = false }
        return try await freshSession(saved, sharedPrimary: primary)
    }

    private func encodeSegment(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }

    public func pair(progress: @Sendable (PairingProgress) async -> Void) async throws -> SessionCredentials {
        try await pairWithHandoff(progress: progress).0
    }

    public func pairWithHandoff(progress: @Sendable (PairingProgress) async -> Void) async throws -> (SessionCredentials, PairingHandoff) {
        guard !operating else { throw EnrollmentError.alreadyEnrolled }
        operating = true
        defer { operating = false }
        var saved: Enrollment
        if let existing = try loadEnrollment() {
            guard existing.partnerID == nil else { throw EnrollmentError.alreadyEnrolled }
            saved = existing
        } else {
            let (msa, refresh) = try await signIn(progress: progress)
            let key = P384.Signing.PrivateKey()
            let id = UUID().uuidString.lowercased()
            saved = Enrollment(deviceID: id, identityKey: key.rawRepresentation,
                               certificate: try Certificate.make(id, key: key), refreshToken: refresh,
                               logicalDeviceID: Self.installationLogicalDeviceID, oauthClientID: profile.clientID)
            let auth = try await authenticate("CreateIdentity", enrollment: saved, msa: msa)
            saved.dcgToken = auth.token
            saved.dcgTokenExpiresAt = auth.expiresAt
            try saveEnrollment(saved)
        }
        let session = try await freshSession(saved)
        var enrollment = session.enrollment
        let msa = session.msaToken
        let pairPath = "/DevicePairingProxy/PairingSessions"
        let version = "?Api-Version=3.0.0"
        let regionHeaders = Locale.current.region.map { ["clientRegionName": $0.identifier] } ?? [:]
        let (data, _) = try await request(pairPath + version, msa: msa,
            headers: regionHeaders, body: ["flow": "QRLINK_CHALLENGEPIN_SIGNIN", "optionalPermission": [], "requiredPermission": []],
            logicalDeviceID: enrollment.dcgLogicalDeviceID)
        guard let start = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = start["pairingSessionId"] as? String, !id.isEmpty,
              let link = start["pairingLink"] as? String, let url = URL(string: link), url.scheme == "https",
              url.user == nil, url.password == nil, let host = url.host?.lowercased(),
              host == "aka.ms" || host == "microsoft.com" || host.hasSuffix(".microsoft.com")
                || host == "live.com" || host.hasSuffix(".live.com") else { throw EnrollmentError.invalidResponse }
        await progress(.qr(url))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(300)
        while clock.now < deadline {
            try Task.checkCancellation()
            let approval: Data
            do {
                (approval, _) = try await request(pairPath + "/" + encodeSegment(id) + version, msa: msa,
                                                  method: "GET", timeout: 45, logicalDeviceID: enrollment.dcgLogicalDeviceID)
            } catch let error as URLError where error.code == .timedOut {
                try await Task.sleep(for: .seconds(2))
                continue
            } catch EnrollmentError.http(let status) where status == 429 || status >= 500 {
                try await Task.sleep(for: .seconds(4))
                continue
            }
            guard let value = try JSONSerialization.jsonObject(with: approval) as? [String: Any],
                  let state = value["state"] as? String else { throw EnrollmentError.invalidResponse }
            switch state {
            case "FAILED", "EXPIRED": throw EnrollmentError.expired
            case "PENDING_PAIRING_PERMISSION_APPROVE": await progress(.awaitingPermission)
            case "DEVICE_PAIRED":
                guard let peer = (value["partnerDcgClientId"] as? String)?.split(separator: ".").first,
                      let partnerID = UUID(uuidString: String(peer)),
                      let popKey = value["partnerDeviceKey"] as? String, !popKey.isEmpty else {
                    throw EnrollmentError.invalidResponse
                }
                let key = P384.Signing.PrivateKey()
                enrollment.partnerID = partnerID.uuidString.lowercased()
                enrollment.trustKey = key.rawRepresentation
                let cert = try Certificate.make("trust_" + enrollment.deviceID, key: key)
                // Keep the WEA identity retryable after a failed/cancelled EnrollDevice request.
                if profile == .phoneLink { try saveEnrollment(enrollment) }
                await progress(.registering)
                if profile == .crossDevice { try Task.checkCancellation() }
                let name = displayName()
                let (result, _) = try await request("/DeviceAuthProxy/EnrollDevice?api-version=1.5.0&pop-device-key=" + encodeSegment(popKey),
                    msa: msa, headers: ["Dcg-Token": session.dcgToken],
                    body: ["certificates": ["SelfSigned": [cert.base64EncodedString()]], "metadata": profile.metadata(displayName: name)],
                    logicalDeviceID: enrollment.dcgLogicalDeviceID)
                guard let response = try JSONSerialization.jsonObject(with: result) as? [String: Any],
                      let certificate = response["accountCert"] as? String, !certificate.isEmpty else {
                    throw EnrollmentError.invalidResponse
                }
                enrollment.accountCertificate = certificate
                enrollment.lastSetDeviceInfoAt = .now
                enrollment.syncedAppVersion = profile.appVersion
                enrollment.syncedDisplayName = name
                try saveEnrollment(enrollment)
                let credentials = SessionCredentials(enrollment: enrollment, msaToken: msa, dcgToken: session.dcgToken, profile: profile)
                let handoff = PairingHandoff(
                    partnerID: partnerID.uuidString.lowercased(),
                    popKey: popKey,
                    msaToken: msa,
                    refreshToken: enrollment.refreshToken,
                    oauthClientID: enrollment.oauthClientID ?? profile.clientID
                )
                return (credentials, handoff)
            default: break
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw EnrollmentError.expired
    }

    /// Enrolls a companion profile (e.g. CrossDevice/WEA) directly from a completed Phone Link
    /// pairing handoff, reusing the verified sign-in token and `partnerDeviceKey` without a second
    /// Microsoft login or QR scan.
    public func enroll(using handoff: PairingHandoff) async throws -> SessionCredentials {
        guard !operating else { throw EnrollmentError.alreadyEnrolled }
        operating = true
        defer { operating = false }
        if let existing = try loadEnrollment() {
            guard existing.partnerID == nil else { throw EnrollmentError.alreadyEnrolled }
        }
        try Task.checkCancellation()
        let identityKey = P384.Signing.PrivateKey()
        let deviceID = UUID().uuidString.lowercased()
        var enrollment = Enrollment(
            deviceID: deviceID,
            identityKey: identityKey.rawRepresentation,
            certificate: try Certificate.make(deviceID, key: identityKey),
            refreshToken: handoff.refreshToken,
            logicalDeviceID: Self.installationLogicalDeviceID,
            oauthClientID: handoff.oauthClientID
        )
        let auth = try await authenticate("CreateIdentity", enrollment: enrollment, msa: handoff.msaToken)
        enrollment.dcgToken = auth.token
        enrollment.dcgTokenExpiresAt = auth.expiresAt

        try Task.checkCancellation()
        let trustKey = P384.Signing.PrivateKey()
        enrollment.partnerID = handoff.partnerID
        enrollment.trustKey = trustKey.rawRepresentation
        let trustCert = try Certificate.make("trust_" + deviceID, key: trustKey)
        let name = displayName()
        let (result, _) = try await request(
            "/DeviceAuthProxy/EnrollDevice?api-version=1.5.0&pop-device-key=" + encodeSegment(handoff.popKey),
            msa: handoff.msaToken,
            headers: ["Dcg-Token": auth.token],
            body: ["certificates": ["SelfSigned": [trustCert.base64EncodedString()]], "metadata": profile.metadata(displayName: name)],
            logicalDeviceID: enrollment.dcgLogicalDeviceID
        )
        guard let response = try JSONSerialization.jsonObject(with: result) as? [String: Any],
              let certificate = response["accountCert"] as? String, !certificate.isEmpty else {
            throw EnrollmentError.invalidResponse
        }
        enrollment.accountCertificate = certificate
        enrollment.lastSetDeviceInfoAt = .now
        enrollment.syncedAppVersion = profile.appVersion
        enrollment.syncedDisplayName = name
        try saveEnrollment(enrollment)
        return SessionCredentials(enrollment: enrollment, msaToken: handoff.msaToken, dcgToken: auth.token, profile: profile)
    }

    private func cacheFileURL(for deviceID: String) -> URL? {
        let base: URL?
        if let deviceCacheDirectory {
            base = deviceCacheDirectory
        } else {
            base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
                .appendingPathComponent("PhoneLinkMac", isDirectory: true)
                .appendingPathComponent("DeviceCache", isDirectory: true)
        }
        guard let base else { return nil }
        let directory = profile == .crossDevice ? base.appendingPathComponent("CrossDevice", isDirectory: true) : base
        return directory.appendingPathComponent(Self.cacheKey(deviceID.lowercased())).appendingPathExtension("json")
    }

    private static func cacheKey(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func loadCachedDevices(for deviceID: String, ownGroupHash: String?) -> AccountDeviceList? {
        guard let url = cacheFileURL(for: deviceID),
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(AccountDeviceList.self, from: data),
              cached.ownGroupHash == ownGroupHash else { return nil }
        return AccountDeviceList(partner: cached.partner, summaries: cached.summaries,
                                 fetchedAt: cached.fetchedAt, isCached: true)
    }

    private func saveCachedDevices(_ list: AccountDeviceList, for deviceID: String) {
        guard let url = cacheFileURL(for: deviceID),
              let data = try? JSONEncoder().encode(list) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
    }

    private func removeCachedDevices(for deviceID: String) {
        for query in inFlightDeviceLists.values { query.task.cancel() }
        inFlightDeviceLists.removeAll()
        guard let url = cacheFileURL(for: deviceID) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// The paired phone's display name and model, read from the device list of the signed-in account.
    /// Skips cloud queries within 24 hours unless `forceCloud` is true, and falls back to cached peers on error.
    public func accountDevices(using credentials: SessionCredentials, otherOwnDeviceIDs: Set<String> = [],
                               forceCloud: Bool = false) async throws -> AccountDeviceList {
        guard credentials.profile == profile else { throw EnrollmentError.invalidResponse }
        let ownID = credentials.enrollment.deviceID.lowercased()
        let otherIDs = Set(otherOwnDeviceIDs.map { $0.lowercased() }).subtracting([ownID])
        let ownIDs = otherIDs.union([ownID])
        let ownGroupHash = otherIDs.isEmpty ? nil : Self.cacheKey(otherIDs.sorted().joined(separator: ","))
        let cached = loadCachedDevices(for: ownID, ownGroupHash: ownGroupHash)
        if !forceCloud, let cached, Date.now.timeIntervalSince(cached.fetchedAt) < 86_400 {
            return cached
        }
        if let existing = inFlightDeviceLists[ownIDs] {
            return try await existing.task.value
        }
        let id = UUID()
        let task = Task {
            do {
                var fresh = try await self.runAccountDevices(id: id, credentials: credentials, ownIDs: ownIDs)
                try Task.checkCancellation()
                fresh.ownGroupHash = ownGroupHash
                self.saveCachedDevices(fresh, for: ownID)
                return fresh
            } catch {
                if !forceCloud, let cached {
                    authLog.warning("Device list fetch failed; using cached peer info")
                    return cached
                }
                throw error
            }
        }
        inFlightDeviceLists[ownIDs] = (id, task)
        return try await task.value
    }

    private func runAccountDevices(id: UUID, credentials: SessionCredentials, ownIDs: Set<String>) async throws -> AccountDeviceList {
        defer {
            if inFlightDeviceLists[ownIDs]?.id == id { inFlightDeviceLists[ownIDs] = nil }
        }
        // Official YourPhone.YPP.Kiota omits Dcg-Token on GetDeviceInfoList and relies on MSA + Accept + DCG headers.
        let (data, _) = try await request("/DeviceAuthProxy/GetDeviceInfoList?api-version=1.5.0&filter=&top=20",
                                          msa: credentials.msaToken, method: "GET",
                                          headers: ["Accept": "application/json"],
                                          retryTransient: true,
                                          logicalDeviceID: credentials.enrollment.dcgLogicalDeviceID)
        guard
              let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw EnrollmentError.invalidResponse
        }
        let partnerID = credentials.enrollment.partnerID?.lowercased()
        let summaries = list.map { entry in
            let rawID = ((entry["id"] as? String) ?? "").lowercased().split(separator: ".").first.map(String.init) ?? ""
            let role: String
            if ownIDs.contains(rawID) { role = "self" }
            else if let partnerID, rawID == partnerID { role = "partner" }
            else { role = "other" }
            let certs = (entry["certificates"] as? [String: Any]) ?? [:]
            let selfSigned = (certs["SelfSigned"] as? [String]) ?? []
            var cnKind: String?
            var validNow: Bool?
            if let b64 = selfSigned.first, let der = Data(base64Encoded: b64),
               let cert = SecCertificateCreateWithData(nil, der as CFData) {
                var cfName: CFString?
                if SecCertificateCopyCommonName(cert, &cfName) == errSecSuccess, let cn = cfName as String? {
                    let lower = cn.lowercased()
                    if role == "self", lower == "trust_" + rawID { cnKind = "trust_self" }
                    else if role == "self", lower == rawID { cnKind = "self_id" }
                    else if lower.hasPrefix("trust_") { cnKind = "trust_other" }
                    else { cnKind = "other_cn" }
                }
                let keys = [kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray
                if let values = SecCertificateCopyValues(cert, keys, nil) as? [CFString: Any] {
                    func extractDate(_ key: CFString) -> Date? {
                        let val = (values[key] as? [CFString: Any])?[kSecPropertyKeyValue]
                        if let d = val as? Date { return d }
                        if let t = val as? Double { return Date(timeIntervalSinceReferenceDate: t) }
                        return nil
                    }
                    if let nb = extractDate(kSecOIDX509V1ValidityNotBefore),
                       let na = extractDate(kSecOIDX509V1ValidityNotAfter) {
                        let now = Date()
                        validNow = nb <= now && now <= na
                    }
                }
            }
            let caps = (entry["capabilities"] as? [Any])?.count ?? 0
            let distinguishedID = (entry["distinguishedDeviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return DeviceListEntrySummary(
                role: role,
                osName: entry["osName"] as? String,
                clientType: entry["clientType"] as? String,
                isEnabled: entry["isEnabled"] as? Bool,
                capabilitiesCount: caps,
                certificateKeys: certs.keys.sorted(),
                selfSignedCount: selfSigned.count,
                selfSignedCNKind: cnKind,
                selfSignedValidNow: validNow,
                registeredDisplayName: role == "self" ? (entry["name"] as? String) ?? (entry["displayName"] as? String) : nil,
                hasDistinguishedDeviceID: distinguishedID?.isEmpty == false
            )
        }
        let partner = partnerID.flatMap { PartnerDeviceInfo.parse(list, partnerID: $0, ownIDs: ownIDs) }
        return AccountDeviceList(partner: partner, summaries: summaries, fetchedAt: .now, isCached: false)
    }

    public func partnerDeviceInfo(using credentials: SessionCredentials) async throws -> PartnerDeviceInfo? {
        try await accountDevices(using: credentials).partner
    }

    public func updateDeviceInfo(using credentials: SessionCredentials? = nil) async throws {
        try await updateDeviceInfo(using: credentials, newAuthorization: nil)
    }

    /// Applies a device-bound DCG resource token to this installation's existing registration.
    public func authorizeDirectShare(msaToken: String, expiresAt: Date) async throws {
        guard !msaToken.isEmpty, expiresAt.timeIntervalSinceNow > 60 else { throw EnrollmentError.expired }
        try await updateDeviceInfo(using: nil, newAuthorization: DeviceInfoAuthorization(token: msaToken, expiresAt: expiresAt))
    }

    private func updateDeviceInfo(using credentials: SessionCredentials?, newAuthorization: DeviceInfoAuthorization?) async throws {
        guard !operating else { throw EnrollmentError.alreadyEnrolled }
        guard var saved = try loadEnrollment(), saved.isActive, let trust = saved.trustKey else {
            throw EnrollmentError.notEnrolled
        }
        guard newAuthorization != nil || !saved.needsDeviceInfoReRegistration else { throw EnrollmentError.deviceInfoAuthorizationRejected }
        operating = true
        defer { operating = false }
        if let credentials {
            guard credentials.profile == profile, credentials.enrollment.deviceID == saved.deviceID else {
                throw EnrollmentError.invalidResponse
            }
        }
        let authorization = newAuthorization ?? saved.deviceInfoAuthorization
        let resolvedCredentials: SessionCredentials
        if let authorization {
            // An unbound OAuth token makes SetDeviceInfo erase the server-issued Windows share ID.
            guard authorization.expiresAt.timeIntervalSinceNow > 60 else {
                throw EnrollmentError.deviceInfoAuthorizationExpired
            }
            let authenticated = try await authenticate("SignIn", enrollment: saved, msa: authorization.token)
            saved.dcgToken = authenticated.token
            saved.dcgTokenExpiresAt = authenticated.expiresAt
            resolvedCredentials = SessionCredentials(enrollment: saved, msaToken: authorization.token,
                                                      dcgToken: authenticated.token, profile: profile)
        } else if let credentials {
            resolvedCredentials = credentials
        } else {
            resolvedCredentials = try await freshSession(saved)
            saved = resolvedCredentials.enrollment
        }
        if let authorization {
            // Preserve the required auth mode even if a successful server write loses its response.
            saved = try loadEnrollment() ?? saved
            saved.deviceInfoAuthorization = authorization
            saved.dcgToken = resolvedCredentials.dcgToken
            saved.dcgTokenExpiresAt = resolvedCredentials.enrollment.dcgTokenExpiresAt
            try saveEnrollment(saved)
        }
        let key = try P384.Signing.PrivateKey(rawRepresentation: trust)
        let cert = try Certificate.make("trust_" + saved.deviceID, key: key)
        let name = displayName()
        if let syncedName = saved.syncedDisplayName, syncedName != name {
            // A request may reach the server even if the response is lost.
            saved.syncedDisplayName = nil
            try saveEnrollment(saved)
        }
        let metadata = profile.metadata(displayName: name)
        let certificates = ["SelfSigned": [cert.base64EncodedString()]]
        do {
            _ = try await request("/DeviceAuthProxy/SetDeviceInfo?api-version=1.5.0&pop-device-key=",
                msa: resolvedCredentials.msaToken, headers: ["Dcg-Token": resolvedCredentials.dcgToken],
                body: ["certificates": certificates, "metadata": metadata], logicalDeviceID: saved.dcgLogicalDeviceID)
        } catch EnrollmentError.http(401) {
            if authorization != nil { throw EnrollmentError.deviceInfoAuthorizationExpired }
            // Reject further metadata writes for this registration until it is removed and paired again.
            saved = try loadEnrollment() ?? saved
            saved.deviceInfoAuthorizationRejected = true
            try saveEnrollment(saved)
            throw EnrollmentError.deviceInfoAuthorizationRejected
        }
        try Task.checkCancellation()
        if newAuthorization != nil {
            let (data, _) = try await request("/DeviceAuthProxy/GetDeviceInfoList?api-version=1.5.0&filter=&top=20",
                msa: resolvedCredentials.msaToken, method: "GET", headers: ["Accept": "application/json"],
                logicalDeviceID: saved.dcgLogicalDeviceID)
            let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
            guard let own = entries.first(where: {
                ($0["id"] as? String)?.lowercased().split(separator: ".").first.map(String.init) == saved.deviceID.lowercased()
            }), own["osName"] as? String == "Windows",
                  let distinguishedID = own["distinguishedDeviceId"] as? String,
                  !distinguishedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EnrollmentError.invalidResponse
            }
        }
        // Token invalidation may have run while the request was in flight.
        saved = try loadEnrollment() ?? saved
        if let authorization {
            saved.deviceInfoAuthorization = authorization
        }
        if newAuthorization != nil { saved.deviceInfoAuthorizationRejected = false }
        saved.lastSetDeviceInfoAt = .now
        saved.syncedAppVersion = profile.appVersion
        saved.syncedDisplayName = name
        try saveEnrollment(saved)
    }

    public func syncDeviceInfoIfNeeded(using credentials: SessionCredentials? = nil, selfSummary: DeviceListEntrySummary? = nil,
                                       refreshMetadata: Bool = true) async throws -> Bool {
        if let credentials, credentials.profile != profile { throw EnrollmentError.invalidResponse }
        guard let saved = try loadEnrollment(), saved.isActive else { throw EnrollmentError.notEnrolled }
        guard !saved.needsDeviceInfoReRegistration else { throw EnrollmentError.deviceInfoAuthorizationRejected }
        let nameChanged = saved.syncedDisplayName != displayName()
        let versionChanged = saved.syncedAppVersion != profile.appVersion
        let stale = saved.lastSetDeviceInfoAt.map { Date.now.timeIntervalSince($0) >= 7 * 86_400 } ?? true
        let certInvalid = selfSummary.map { $0.selfSignedCNKind != "trust_self" || $0.selfSignedValidNow != true } ?? false
        guard nameChanged || (refreshMetadata && (versionChanged || stale || certInvalid)) else { return false }
        try await updateDeviceInfo(using: credentials)
        return true
    }

    public func unlink() async throws {
        guard !operating, let saved = try loadEnrollment() else { throw EnrollmentError.notEnrolled }
        operating = true
        defer { operating = false }
        let credentials = try await freshSession(saved)
        let headers = ["Dcg-Token": credentials.dcgToken]
        let path = "/DeviceAuthProxy/UnlinkDevice?api-version=1.5.0&device-id=" + encodeSegment(saved.deviceID)
        if let (data, status) = try? await request(path, msa: credentials.msaToken, headers: headers, logicalDeviceID: saved.dcgLogicalDeviceID), status != 202 {
            let response = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if data.isEmpty || (response != nil && response?["error"] == nil && response?["code"] == nil) {
                removeCachedDevices(for: saved.deviceID)
                try removeEnrollment()
                return
            }
        }
        let (data, _) = try await request("/DeviceAuthProxy/GetDeviceInfoList?api-version=1.5.0&filter=&top=20",
                                          msa: credentials.msaToken, method: "GET",
                                          headers: ["Accept": "application/json"],
                                          retryTransient: true, logicalDeviceID: saved.dcgLogicalDeviceID)
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              Self.deviceListConfirmsUnlink(list, deviceID: saved.deviceID) else { throw EnrollmentError.unlinkUnconfirmed }
        removeCachedDevices(for: saved.deviceID)
        try removeEnrollment()
    }

    /// True when a complete device list no longer holds this Mac. Entry ids can carry a suffix
    /// after the device id ("<id>.Prod"), so only the part before the first dot is compared.
    package static func deviceListConfirmsUnlink(_ list: [[String: Any]], deviceID: String) -> Bool {
        guard list.count < 20 else { return false }
        let own = deviceID.lowercased()
        return list.allSatisfy { entry in
            guard let id = (entry["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let key = id.split(separator: ".").first else { return false }
            return key != own
        }
    }

    /// Removes the saved registration from this Mac without contacting Microsoft. This is the way
    /// out when the server cannot be reached or no longer accepts the saved sign-in; the account's
    /// device list may keep this Mac until it is removed there.
    public func forgetLocally() throws {
        guard !operating else { throw EnrollmentError.alreadyEnrolled }
        let saved = try? loadEnrollment()
        try removeEnrollment()
        if let saved { removeCachedDevices(for: saved.deviceID) }
    }
}
