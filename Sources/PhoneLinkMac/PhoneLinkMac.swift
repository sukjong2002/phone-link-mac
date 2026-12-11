import AppKit
import Contacts
import CoreImage.CIFilterBuiltins
import CryptoKit
import ImageIO
import IOKit.pwr_mgt
import Network
import OSLog
import PLAuth
import PLFeatures
import PLRelay
import PLWire
import ServiceManagement
import SwiftUI
import UserNotifications
import UniformTypeIdentifiers

private func L(_ key: String, _ fallback: String) -> String {
    PLL10n.string(key, fallback: fallback)
}

private func LF(_ key: String, _ fallback: String, _ args: CVarArg...) -> String {
    PLL10n.format(key, fallback: fallback, arguments: args)
}

private func messageDisplayBody(_ message: PhoneMessage) -> String {
    switch message.bodyPlaceholder {
    case .multimediaMessage:
        return L("message.placeholder.mms", "Multimedia message")
    case .rcsAttachment:
        return L("message.placeholder.rcsAttachment", "RCS attachment")
    case .none:
        return message.body
    }
}

/// How the connection should look at a glance: drives the status dot and the menu bar icon.
enum ConnectionTone { case idle, working, connected, problem }

/// Where the link to the phone stands. Logic branches on the case; the wording lives in `text`.
enum ConnectionState: Equatable {
    case idle, checkingSavedEnrollment, waitingForNetwork, connecting, reconnecting
    /// The Mac is going to sleep; the phone session was closed and reopens on wake.
    case sleeping
    /// Connected through Microsoft's relay; originals and file sharing need `direct`.
    case relay
    /// Connected over the direct Nano link.
    case direct
    case disconnected, needsKeychain, needsAccount, linkToWindowsDisabled

    var text: String {
        switch self {
        case .idle: L("connection.idle", "Waiting to Connect")
        case .checkingSavedEnrollment: L("connection.checkingSavedEnrollment", "Checking Saved Connection")
        case .waitingForNetwork: L("connection.waitingForNetwork", "Waiting for Network")
        case .connecting: L("connection.connecting", "Connecting")
        case .reconnecting: L("connection.reconnecting", "Reconnecting")
        case .sleeping: L("connection.sleeping", "Mac Sleeping")
        case .relay: L("connection.relay", "Relay Connection")
        case .direct: L("connection.direct", "Direct Connection")
        case .disconnected: L("connection.disconnected", "Disconnected")
        case .needsKeychain: L("connection.needsKeychain", "Keychain Access Needed")
        case .needsAccount: L("connection.needsAccount", "Microsoft Account Needed")
        case .linkToWindowsDisabled: L("connection.linkToWindowsDisabled", "Link to Windows Is Off")
        }
    }

    var tone: ConnectionTone {
        switch self {
        case .idle, .waitingForNetwork, .sleeping: .idle
        case .checkingSavedEnrollment, .connecting, .reconnecting: .working
        case .relay, .direct: .connected
        case .disconnected, .needsKeychain, .needsAccount, .linkToWindowsDisabled: .problem
        }
    }
}

enum PairingStep {
    case phoneLink, fileReceiving

    var title: String {
        switch self {
        case .phoneLink: L("pairing.step.phoneLink", "Connect Phone")
        case .fileReceiving: L("pairing.step.fileReceiving", "Set Up Receiving Files from Phone")
        }
    }
}

enum FileReceivingState: Equatable {
    case needsSetup, waitingForPhone, connecting, ready, failed(String)

    var text: String {
        switch self {
        case .needsSetup: L("fileReceiving.state.needsSetup", "Setup Needed")
        case .waitingForPhone: L("fileReceiving.state.waitingForPhone", "Waiting for Phone")
        case .connecting: L("fileReceiving.state.connecting", "Connecting")
        case .ready: L("fileReceiving.state.ready", "Ready")
        case .failed: L("fileReceiving.state.failed", "Error")
        }
    }
}

/// Files that just landed in Downloads, shown as one line that clears itself.
struct SavedNotice: Equatable {
    let id = UUID()
    let urls: [URL]
    /// Shared from the phone, rather than downloaded from the list.
    let received: Bool
    var title: String {
        let name = urls.last?.lastPathComponent ?? ""
        return urls.count > 1 ? LF("notice.savedMore", "%1$@ and %2$lld others", name, Int64(urls.count - 1)) : name
    }
    var detail: String {
        received ? L("notice.saved.received", "Received from your phone and saved to Downloads")
                 : L("notice.saved.downloaded", "Saved to Downloads")
    }
}

/// A file-list read that stopped before the end. `partial` means some files arrived and stay listed.
struct FileListIssue: Equatable {
    let partial: Bool
    /// The underlying reason, shown beside the title (truncated, full text on hover).
    let detail: String
    var title: String {
        partial ? L("files.issue.partialTitle", "Only loaded part of the file list")
                : L("files.issue.failedTitle", "Could not load phone file list")
    }
}

/// A text the user just sent. It lives in the thread until the phone's own copy of the
/// message shows up in the next sync, so the user always sees what happened to it.
struct PendingSend: Identifiable, Equatable {
    enum State: Equatable { case sending, awaitingConfirmation, unconfirmed, sent, failed(String) }
    let id = UUID()
    let threadId: Int64?
    let to: String
    let body: String
    let date = Date()
    var state: State = .sending
}

/// A single-line status notice in the files/photos views, with semantic tone.
struct FileNotice: Equatable {
    enum Kind: Equatable { case info, success, error }
    let text: String
    let kind: Kind
}

/// Optional contact lookup, so threads can show names instead of numbers and compose can suggest contacts.
/// Off by default: macOS only asks for Contacts access once the user turns it on.
@MainActor @Observable
final class ContactBook {
    struct Entry: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let number: String
        let digits: String
    }

    private(set) var enabled = UserDefaults.standard.bool(forKey: "showContactNames")
    private(set) var denied = false
    private var names: [String: String] = [:]
    private(set) var entries: [Entry] = []

    /// Numbers match on their last eight digits, so +82 10-1234-5678 equals 010-1234-5678.
    private nonisolated static func key(_ number: String) -> String {
        let digits = number.filter(\.isNumber)
        return String(digits.suffix(8))
    }

    func name(for address: String) -> String? {
        guard enabled else { return nil }
        return names[Self.key(address)]
    }

    func search(_ query: String, limit: Int = 6) -> [Entry] {
        guard enabled else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let queryDigits = trimmed.filter(\.isNumber)
        var matches: [Entry] = []
        for entry in entries {
            if entry.name.localizedStandardContains(trimmed)
                || (!queryDigits.isEmpty && entry.digits.contains(queryDigits)) {
                matches.append(entry)
                if matches.count >= limit { break }
            }
        }
        return matches
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "showContactNames")
        enabled = on
        denied = false
        if on { load() } else { names = [:]; entries = [] }
    }

    func loadIfEnabled() { if enabled { load() } }

    func refreshPermission() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        if status == .authorized {
            denied = false
            if enabled && entries.isEmpty { load() }
        } else if status == .denied || status == .restricted {
            denied = true
            enabled = false
        }
    }

    private func load() {
        Task {
            let granted = (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
            guard granted else {
                enabled = false
                denied = true
                UserDefaults.standard.set(false, forKey: "showContactNames")
                return
            }
            let loaded = await Task.detached { () -> ([String: String], [Entry]) in
                let keys: [CNKeyDescriptor] = [
                    CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                    CNContactOrganizationNameKey as CNKeyDescriptor,
                    CNContactPhoneNumbersKey as CNKeyDescriptor
                ]
                var found: [String: String] = [:]
                var list: [Entry] = []
                var seen: Set<String> = []
                try? CNContactStore().enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { contact, _ in
                    let name = CNContactFormatter.string(from: contact, style: .fullName) ?? contact.organizationName
                    guard !name.isEmpty else { return }
                    for phone in contact.phoneNumbers {
                        let raw = phone.value.stringValue
                        let k = ContactBook.key(raw)
                        found[k] = name
                        let digits = raw.filter(\.isNumber)
                        guard !digits.isEmpty else { continue }
                        let id = "\(name)|\(k)"
                        if seen.insert(id).inserted {
                            list.append(Entry(id: id, name: name, number: raw, digits: digits))
                        }
                    }
                }
                list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return (found, list)
            }.value
            names = loaded.0
            entries = loaded.1
        }
    }
}

private enum DeviceDisplayNamePreference {
    static let enabledKey = "useCustomDeviceName"
    static let nameKey = "customDeviceName"
    static let defaultName = RegistrationProfile.defaultDisplayName

    static var enabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var savedName: String { UserDefaults.standard.string(forKey: nameKey) ?? "" }

    static func currentName() -> String {
        let name = savedName
        return enabled && !name.isEmpty ? name : defaultName
    }
}

enum DeviceNamePrompt {
    case initialRegistration
    case changeName
}

@MainActor @Observable
final class Model {
    private static let connectionLog = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Connection")
    #if PHONELINK_DATA_PROTECTION_KEYCHAIN
    private let enrollment = EnrollmentClient(useDataProtection: true, displayName: DeviceDisplayNamePreference.currentName)
    private let crossDevice = EnrollmentClient(profile: .crossDevice, useDataProtection: true, displayName: DeviceDisplayNamePreference.currentName)
    #else
    private let enrollment = EnrollmentClient(displayName: DeviceDisplayNamePreference.currentName)
    private let crossDevice = EnrollmentClient(profile: .crossDevice, displayName: DeviceDisplayNamePreference.currentName)
    #endif
    var linked = false
    private(set) var pairingStep: PairingStep?
    private(set) var pairing: PairingProgress?
    private(set) var pairingCancelling = false
    private(set) var fileReceivingState: FileReceivingState = .needsSetup
    private(set) var fileReceivingSetupNote: String?
    var canSetUpFileReceiving: Bool { linked && crossDeviceEnrollment == nil }
    private(set) var link: ConnectionState = .idle
    /// The protocol-level wording, shown in tooltips and diagnostics.
    var connection: String { link.text }
    var tone: ConnectionTone { link.tone }
    var status: PhoneStatus?
    /// Why the link is down or could not be set up. Failed actions go to `actionError` instead.
    var error: String?
    /// A single action that failed (reply, ring, attachment…). Shown briefly, paused while hovered.
    private(set) var actionError: String?
    private var actionErrorTask: Task<Void, Never>?
    private var actionErrorPaused = false

    func reportActionError(_ text: String) {
        actionError = text
        AccessibilityNotification.Announcement(text).post()
        scheduleActionErrorClear()
    }

    func setActionErrorPaused(_ paused: Bool) {
        actionErrorPaused = paused
        if paused {
            actionErrorTask?.cancel()
            actionErrorTask = nil
        } else if actionError != nil {
            scheduleActionErrorClear()
        }
    }

    private func scheduleActionErrorClear() {
        actionErrorTask?.cancel()
        guard !actionErrorPaused else { return }
        actionErrorTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.actionError = nil
        }
    }

    func clearActionError() {
        actionErrorTask?.cancel()
        actionErrorTask = nil
        actionErrorPaused = false
        actionError = nil
    }
    var notifications: [PhoneNotification] = []
    private(set) var notificationRecovery = NotificationSyncRecovery()
    /// Notifications the user cleared that are waiting out the undo window or the phone's acknowledgement.
    var hiddenNotificationIDs: Set<String> = []
    var undoNote: UndoNote?
    private var undoTask: Task<Void, Never>?

    let banners = BannerCenter()
    /// Shows live phone notifications in the app's own banner instead of Notification Center.
    var useAppBanner = UserDefaults.standard.object(forKey: "useAppBanner") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(useAppBanner, forKey: "useAppBanner")
            if !useAppBanner { banners.dismissAll() }
        }
    }

    /// Seconds a banner stays on screen; 0 keeps it until it is closed.
    var bannerSeconds = UserDefaults.standard.object(forKey: "bannerSeconds") as? Int ?? 15 {
        didSet { UserDefaults.standard.set(bannerSeconds, forKey: "bannerSeconds") }
    }

    /// Notifications that arrived after the menu or window was last looked at; drives the menu bar dot.
    var lastLook = Date()
    /// Notifications that arrived since the 알림 tab was last on screen; drives the sidebar badge.
    var lastViewedNotifications = Date()
    var unseenNotificationCount: Int { visibleNotifications.filter { $0.posted > lastViewedNotifications }.count }
    func markNotificationsViewed() { lastViewedNotifications = .now }

    var hasNewNotifications: Bool { notifications.contains { $0.posted > lastLook } }
    func markNotificationsSeen() { lastLook = .now }

    func previewBanner() {
        guard let item = notifications.first else { return }
        banners.show(item, appName: appDisplayName(for: item), icon: appIcon(for: item.packageName), preview: true)
    }

    struct UndoNote: Equatable { let message: String; let ids: [String] }

    var visibleNotifications: [PhoneNotification] {
        notifications.filter { !hiddenNotificationIDs.contains($0.id) && !Self.isOverflowSummary($0) }
    }

    /// One UI posts "N개 알림 더보기" from System UI when the shade overflows. It stands in for
    /// notifications this list already shows, so it is noise here.
    private static func isOverflowSummary(_ item: PhoneNotification) -> Bool {
        item.packageName == "com.android.systemui"
            && item.title.range(of: #"^\d+개 알림 더보기$"#, options: .regularExpression) != nil
    }
    var conversations: [PhoneConversation] = []
    var messages: [PhoneMessage] = [] {
        didSet { messagesByThread = Dictionary(grouping: messages, by: \.threadId) }
    }
    /// `messages` grouped by conversation, in the same (date) order. Rebuilt once per sync so a
    /// thread and the search do not walk every message on each view update.
    private(set) var messagesByThread: [Int64: [PhoneMessage]] = [:]
    var selectedConversationId: Int64?
    var composing = false
    var pane: Pane? = .messages
    var unreadOnly = false
    var retryAt: Date?
    var syncing = false
    var syncResult: String?
    var diagnostics: [String] = []
    var busy = false
    private(set) var deviceName = DeviceDisplayNamePreference.currentName()
    private(set) var deviceNamePrompt: DeviceNamePrompt?
    var deviceNameDraft = ""
    private var deviceInfoRejectedProfiles: Set<RegistrationProfile> = []
    private var didDiagnoseDirectShare = false
    var canReRegisterDeviceName: Bool { linked && !deviceInfoRejectedProfiles.isEmpty }
    var canSaveDeviceName: Bool {
        guard !busy, !shuttingDown, let prompt = deviceNamePrompt else { return false }
        let name = deviceNameDraft.trimmingCharacters(in: .whitespaces)
        let canSubmit = prompt == .initialRegistration ? !linked : linked && name != deviceName
        return canSubmit && !name.isEmpty && !deviceNameDraft.unicodeScalars.contains {
            $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
        }
    }
    var attemptNanoOnReconnect = UserDefaults.standard.object(forKey: "attemptNanoOnReconnect") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(attemptNanoOnReconnect, forKey: "attemptNanoOnReconnect")
            if attemptNanoOnReconnect, link == .relay {
                retryNano()
            }
        }
    }
    var smsTo = ""
    var smsBody = ""
    var drafts: [Int64: String] = [:]
    var pending: [PendingSend] = []
    var clipboardEnabled = UserDefaults.standard.object(forKey: "clipboardEnabled") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(clipboardEnabled, forKey: "clipboardEnabled")
            clipboardChange = NSPasteboard.general.changeCount
            receivedClipboardHash = nil
            Task { await phone?.setClipboardEnabled(clipboardEnabled) }
        }
    }
    private var clipboardChange = NSPasteboard.general.changeCount
    private var receivedClipboardHash: SHA256.Digest?
    private var clipboardMonitor: Task<Void, Never>?
    var confirmUnlink = false
    var confirmMarkAllRead = false
    /// Set briefly when clicking a notification in the menu bar popover to scroll to and highlight it.
    var highlightedNotificationID: String?
    /// Set when the server-side unlink failed, to offer clearing this Mac's copy alone.
    var unlinkFailure: String?
    var loginItem = SMAppService.mainApp.status == .enabled
    private var phone: Phone?
    private var phoneSessionID: UUID?
    private var deviceDetailsTask: Task<Void, Never>?
    private var crossDeviceEnrollment: Enrollment?
    private var crossDeviceID: String?
    private var crossDeviceKeychainReadable = true
    private var activeCredentials: SessionCredentials?
    private var firstCrossDeviceCredentials: SessionCredentials?
    private var fileReceivingPhone: Phone?
    private var fileReceivingSessionID: UUID?
    private var fileReceivingTask: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var reconnect: Task<Void, Never>?
    private var shuttingDown = false
    private let pathMonitor = NWPathMonitor()
    private var previousPath: NWPath?
    private var started = false
    var needsKeychainRetry = false
    let contacts = ContactBook()
    var phoneInfo: PartnerDeviceInfo? = Model.cachedPhoneInfo()
    var homeWallpaper: NSImage? = Model.cachedWallpaper(.home)
    var lockWallpaper: NSImage? = Model.cachedWallpaper(.lock)
    var wallpaperNote: String?
    private(set) var fileCatalog: PhoneFileCatalog?
    private var fileCatalogLoad: Task<Void, Never>?
    private var loadPhotoPages = false
    var files: [PhoneFile] = []
    var filesHaveMore = true
    var filesBusy = false
    var fileTransferBusy = false
    var mediaPhotos: [PhonePhoto] = []
    var appIcons: [String: PhoneAppInfo] = [:]
    @ObservationIgnored private let decodedAppIcons = NSCache<NSString, NSImage>()
    @ObservationIgnored private var customNotificationCategories: [String: UNNotificationCategory] = [:]
    @ObservationIgnored private var customNotificationCategoryOrder: [String] = []
    @ObservationIgnored private var loadedNotificationCategories = false
    @ObservationIgnored private var notificationCategoryEpoch = 0
    @ObservationIgnored private var registeredCategorySignatures: Set<NotificationCategories.CategorySignature> = []
    var downloadingAttachmentIDs: Set<Int64> = []
    private(set) var downloadTask: Task<Void, Never>?
    var fileNotice: FileNotice?
    /// Why the last file-list read stopped short. Kept apart from fileNotice so the 사진 tab,
    /// which normally lists photos without the file catalog, never shows a file-list failure.
    var fileListIssue: FileListIssue?
    var savedFile: URL?
    /// The line that says what just arrived in Downloads. `savedFile` outlives it for the preview's 열기.
    var savedNotice: SavedNotice?
    var canTransferFiles: Bool { link == .direct && !fileTransferBusy }
    private(set) var nanoConnecting = false
    private(set) var nanoFailure: String?
    private var restarting = false
    /// Set between system sleep and the next full wake. Dark wakes (Power Nap) bring the network
    /// back for long stretches; reconnecting then would show the Mac as connected on the phone
    /// while the lid is closed.
    private var asleep = false
    private var activeEnrollment: Enrollment?
    var notificationStatus: UNAuthorizationStatus = .notDetermined
    private var requestedNotificationAuth = false

    // MARK: Phone identity (name, model, wallpapers)

    private static var cacheFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PhoneLinkMac")
    }

    private static func wallpaperFile(_ kind: PhoneWallpaper.Kind) -> URL {
        cacheFolder.appendingPathComponent("wallpaper-\(kind.rawValue).img")
    }

    static func cachedPhoneInfo() -> PartnerDeviceInfo? {
        UserDefaults.standard.data(forKey: "phoneInfo").flatMap { try? JSONDecoder().decode(PartnerDeviceInfo.self, from: $0) }
    }

    static func cachedWallpaper(_ kind: PhoneWallpaper.Kind) -> NSImage? {
        (try? Data(contentsOf: wallpaperFile(kind))).flatMap { NSImage(data: $0) }
    }

    private var cachedWallpaperIDs: [PhoneWallpaper.Kind: Int64] {
        var ids: [PhoneWallpaper.Kind: Int64] = [:]
        for kind in [PhoneWallpaper.Kind.home, .lock] {
            let key = "wallpaperID\(kind.rawValue)"
            if UserDefaults.standard.object(forKey: key) != nil, Model.cachedWallpaper(kind) != nil {
                ids[kind] = Int64(UserDefaults.standard.integer(forKey: key))
            }
        }
        return ids
    }

    private func loadPhoneDetails(credentials: SessionCredentials, session: Phone, queryDeviceList: Bool) async {
        var selfSummary: DeviceListEntrySummary?
        if queryDeviceList {
            let otherID = crossDeviceID
            if crossDeviceKeychainReadable, pairingStep != .fileReceiving {
                do {
                    let devices = try await enrollment.accountDevices(using: credentials, otherOwnDeviceIDs: Set([otherID].compactMap { $0 }))
                    try Task.checkCancellation()
                    guard phone === session else { return }
                    if crossDeviceID == otherID, pairingStep != .fileReceiving {
                        let text = devices.summaries.map(\.descriptionText).joined(separator: "; ")
                        Self.connectionLog.log("Device list summary (cached=\(devices.isCached, privacy: .public), \(devices.summaries.count, privacy: .public)): \(text, privacy: .public)")
                        if devices.isCached {
                            note(LF("diag.deviceListCached", "Device list (%lld, cached): %@", Int64(devices.summaries.count), text))
                        } else {
                            note(LF("diag.deviceList", "Device list (%lld): %@", Int64(devices.summaries.count), text))
                        }
                        if let info = devices.partner {
                            phoneInfo = info
                            UserDefaults.standard.set(try? JSONEncoder().encode(info), forKey: "phoneInfo")
                            note(LF("diag.deviceInfoFields", "Device info fields: %@", (info.fieldNames ?? []).joined(separator: ", ")))
                        }
                        let own = devices.summaries.filter { $0.role == "self" }
                        selfSummary = own.first { $0.clientType == credentials.profile.clientType } ?? (otherID == nil ? own.first : nil)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard phone === session else { return }
                    Self.connectionLog.error("Device list query failed: \(error.localizedDescription, privacy: .public)")
                    note(LF("diag.phoneNameFailed", "Failed to fetch phone name: %@", error.localizedDescription))
                }
            }
        }
        do {
            try Task.checkCancellation()
            if try await enrollment.syncDeviceInfoIfNeeded(using: credentials, selfSummary: selfSummary,
                                                           refreshMetadata: queryDeviceList) {
                guard phone === session else { return }
                Self.connectionLog.log("SetDeviceInfo synced with account")
                note(L("diag.deviceInfoSynced", "Device info synced (SetDeviceInfo)"))
            }
        } catch EnrollmentError.deviceInfoAuthorizationRejected {
            guard phone === session, !Task.isCancelled else { return }
            deviceInfoRejectedProfiles.insert(.phoneLink)
        } catch {
            guard phone === session, !Task.isCancelled else { return }
            Self.connectionLog.error("SetDeviceInfo sync failed: \(error.localizedDescription, privacy: .public)")
            note(LF("diag.deviceInfoSyncFailed", "Failed to sync device info: %@", error.localizedDescription))
        }
        guard phone === session, !Task.isCancelled else { return }
        do {
            let result = try await session.wallpapers(cachedIDs: cachedWallpaperIDs)
            guard phone === session else { return }
            switch result.status {
            case .ok:
                wallpaperNote = nil
                for item in result.wallpapers {
                    guard let image = NSImage(data: item.data) else { continue }
                    try? FileManager.default.createDirectory(at: Model.cacheFolder, withIntermediateDirectories: true)
                    try? item.data.write(to: Model.wallpaperFile(item.kind), options: .atomic)
                    UserDefaults.standard.set(Int(item.id), forKey: "wallpaperID\(item.kind.rawValue)")
                    if item.kind == .home { homeWallpaper = image } else { lockWallpaper = image }
                }
                note(LF("diag.wallpapersReceived", "Received %lld wallpapers", Int64(result.wallpapers.count)))
            case .syncDisabled:
                wallpaperNote = L("wallpaper.syncOff", "Wallpaper sync is turned off on your phone.")
            case .needsPermission:
                wallpaperNote = L("wallpaper.permissionNeeded", "Allow wallpaper access on your phone to show it here.")
            case let .unknown(code):
                note(LF("diag.wallpaperStatus", "Wallpaper response status %@", String(code)))
            }
        } catch {
            guard phone === session else { return }
            note(LF("diag.wallpaperFailed", "Wallpaper request failed: %@", error.localizedDescription))
        }
    }

    private func forgetPhoneDetails() {
        phoneInfo = nil
        homeWallpaper = nil
        lockWallpaper = nil
        wallpaperNote = nil
        let defaults = UserDefaults.standard
        for key in ["phoneInfo", "wallpaperID1", "wallpaperID2"] { defaults.removeObject(forKey: key) }
        try? FileManager.default.removeItem(at: Model.cacheFolder)
    }

    /// What the link means for the user; the protocol name stays in the tooltip.
    var connectionLabel: String {
        switch link {
        case .direct: L("connection.connected", "Connected")
        case .relay: L("connection.connectedLimited", "Connected (Limited)")
        default: link.text
        }
    }

    var unreadTotal: Int { conversations.reduce(0) { $0 + $1.unreadCount } }
    var unreadConversationCount: Int { conversations.count { $0.unreadCount > 0 } }

    private func setConnection(_ state: ConnectionState) {
        link = state
        if state.tone == .connected { retryAt = nil }
    }

    func note(_ text: String) {
        let stamp = Date.now.formatted(Date.FormatStyle(date: .omitted, time: .standard, locale: .autoupdatingCurrent))
        diagnostics.append("\(stamp)  \(text)")
        if diagnostics.count > 40 { diagnostics.removeFirst(diagnostics.count - 40) }
    }

    func showDeviceNamePrompt(_ prompt: DeviceNamePrompt) {
        guard !busy, !shuttingDown, pairingStep == nil, deviceNamePrompt == nil,
              linked == (prompt == .changeName) else { return }
        deviceNameDraft = deviceName
        deviceNamePrompt = prompt
    }

    func cancelDeviceNamePrompt() {
        deviceNamePrompt = nil
    }

    func saveDeviceName() {
        guard canSaveDeviceName, let prompt = deviceNamePrompt else { return }
        let name = deviceNameDraft.trimmingCharacters(in: .whitespaces)
        deviceName = name
        let defaults = UserDefaults.standard
        defaults.set(name, forKey: DeviceDisplayNamePreference.nameKey)
        defaults.set(name != DeviceDisplayNamePreference.defaultName, forKey: DeviceDisplayNamePreference.enabledKey)
        switch prompt {
        case .initialRegistration: beginPairing(fileReceivingOnly: false)
        case .changeName: wake()
        }
        deviceNamePrompt = nil
    }

    func importDirectShareAuthorization(from file: String) async {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = object["access_token"] as? String, !token.isEmpty,
                  let audience = object["audience"] as? String,
                  let components = URLComponents(string: "?" + audience),
                  components.queryItems?.first(where: { $0.name == "scope" })?.value == "service::msatoken.dcg.microsoft.com::SAPI",
                  let expiry = object["expires_at"] as? String,
                  let expiresAt = ISO8601DateFormatter().date(from: expiry) else {
                throw EnrollmentError.invalidResponse
            }
            for client in [enrollment, crossDevice] {
                guard try await client.hasActiveEnrollment() else { continue }
                try await client.authorizeDirectShare(msaToken: token, expiresAt: expiresAt)
                let profile = await client.profile
                Self.connectionLog.notice("Direct Share device-bound authorization saved for \(profile.clientType, privacy: .public)")
            }
        } catch {
            self.error = error.localizedDescription
            Self.connectionLog.error("Direct Share authorization import failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func start() {
        guard !started else { return }
        started = true
        banners.model = self
        refreshNotificationStatus()
        contacts.loadIfEnabled()
        loadEnrollment()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let previous = self.previousPath
                self.previousPath = path
                await self.phone?.updateMacNetwork(path)
                await self.fileReceivingPhone?.updateMacNetwork(path)
                guard path.status == .satisfied else { return }
                let wasSatisfied = previous?.status == .satisfied
                let primaryChanged = previous.map {
                    $0.availableInterfaces.first?.type != path.availableInterfaces.first?.type
                } ?? false
                if !wasSatisfied || self.phone == nil {
                    self.wake(automatically: true)
                } else if primaryChanged {
                    self.retryNano()
                }
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        clipboardMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self else { return }
                self.checkClipboard()
            }
        }
    }

    func loadEnrollment() {
        guard !busy else { return }
        busy = true
        setConnection(.checkingSavedEnrollment)
        Task {
            do {
                let saved = try await enrollment.activeEnrollment()
                activeEnrollment = saved
                linked = saved != nil
                deviceInfoRejectedProfiles = saved?.needsDeviceInfoReRegistration == true ? [.phoneLink] : []
                if linked { await loadFileReceivingEnrollment() }
                if linked { refreshNotificationStatus(requestIfNeeded: true) }
                if let saved {
                    // Decrypting the caches can take a while with many photos; keep it off the main thread.
                    let cached = await Task.detached {
                        (messaging: Phone.cachedMessaging(for: saved), photos: Phone.cachedPhotos(for: saved),
                         icons: Phone.cachedAppIcons(for: saved))
                    }.value
                    if let snapshot = cached.messaging {
                        conversations = snapshot.conversations
                        messages = snapshot.messages
                    }
                    if let cachedPhotos = cached.photos { mediaPhotos = cachedPhotos }
                    if let cachedIcons = cached.icons {
                        appIcons = cachedIcons
                        decodedAppIcons.removeAllObjects()
                    }
                }
                needsKeychainRetry = false
                error = nil
                setConnection(.idle)
            } catch {
                needsKeychainRetry = true
                self.error = error.localizedDescription
                setConnection(.needsKeychain)
            }
            busy = false
            resume()
        }
    }

    private func loadFileReceivingEnrollment() async {
        do {
            crossDeviceEnrollment = try await crossDevice.activeEnrollment()
            if crossDeviceEnrollment?.needsDeviceInfoReRegistration == true {
                deviceInfoRejectedProfiles.insert(.crossDevice)
            } else {
                deviceInfoRejectedProfiles.remove(.crossDevice)
            }
            crossDeviceID = if let crossDeviceEnrollment { crossDeviceEnrollment.deviceID } else { try await crossDevice.savedDeviceID() }
            crossDeviceKeychainReadable = true
            fileReceivingState = crossDeviceEnrollment == nil ? .needsSetup : .waitingForPhone
        } catch {
            crossDeviceKeychainReadable = false
            fileReceivingState = .failed(error.localizedDescription)
            Self.connectionLog.error("File receiving registration could not be read: \(error.localizedDescription, privacy: .public)")
        }
    }

    func setUpFileReceiving() { beginPairing(fileReceivingOnly: true) }

    private func beginPairing(fileReceivingOnly: Bool) {
        guard !busy, !shuttingDown, fileReceivingOnly ? canSetUpFileReceiving : !linked else { return }
        busy = true
        pairingStep = fileReceivingOnly ? .fileReceiving : .phoneLink
        pairing = nil
        pairingCancelling = false
        fileReceivingSetupNote = nil
        if !fileReceivingOnly { error = nil }
        work = Task {
            var first: SessionCredentials?
            defer {
                pairing = nil
                pairingStep = nil
                pairingCancelling = false
                busy = false
                work = nil
                if !shuttingDown {
                    if let first { launch(first) }
                    else if let phone, tone == .connected {
                        startFileReceiving(after: phone)
                    } else { resume() }
                }
            }
            if !fileReceivingOnly {
                let handoff: PairingHandoff
                do {
                    let (credentials, pairHandoff) = try await enrollment.pairWithHandoff { [weak self] phase in
                        await self?.show(phase, step: .phoneLink)
                    }
                    first = credentials
                    handoff = pairHandoff
                    activeCredentials = credentials
                    activeEnrollment = credentials.enrollment
                    linked = true
                    refreshNotificationStatus(requestIfNeeded: true)
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                    return
                }
                guard !Task.isCancelled else { return }
                await loadFileReceivingEnrollment()
                guard crossDeviceKeychainReadable, crossDeviceEnrollment == nil, !Task.isCancelled else { return }
                do {
                    let credentials = try await crossDevice.enroll(using: handoff)
                    crossDeviceEnrollment = credentials.enrollment
                    crossDeviceID = credentials.enrollment.deviceID
                    firstCrossDeviceCredentials = credentials
                    fileReceivingState = .waitingForPhone
                } catch {
                    await loadFileReceivingEnrollment()
                    if !Task.isCancelled, crossDeviceEnrollment == nil {
                        fileReceivingSetupNote = LF("fileReceiving.setupAutoFailed", "Could not set up file receiving automatically. You can set it up again in the Files tab. %@", error.localizedDescription)
                    }
                }
                return
            }
            guard !Task.isCancelled else { return }
            pairing = nil
            pairingStep = .fileReceiving
            await loadFileReceivingEnrollment()
            guard crossDeviceKeychainReadable, crossDeviceEnrollment == nil, !Task.isCancelled else { return }
            do {
                let credentials = try await crossDevice.pair { [weak self] phase in
                    await self?.show(phase, step: .fileReceiving)
                }
                crossDeviceEnrollment = credentials.enrollment
                crossDeviceID = credentials.enrollment.deviceID
                firstCrossDeviceCredentials = credentials
                fileReceivingState = .waitingForPhone
            } catch {
                await loadFileReceivingEnrollment()
                if !Task.isCancelled, crossDeviceEnrollment == nil {
                    fileReceivingSetupNote = LF("fileReceiving.setupFailed", "Could not set up file receiving. %@", error.localizedDescription)
                }
            }
        }
    }

    private func show(_ progress: PairingProgress, step: PairingStep) {
        guard pairingStep == step, !pairingCancelling, !shuttingDown else { return }
        pairing = progress
    }

    func cancelPairing() {
        guard pairingStep != nil else { return }
        pairingCancelling = true
        work?.cancel()
    }

    /// `localOnly` skips the server and clears only what this Mac has saved.
    func unlink(localOnly: Bool = false, reRegister: Bool = false) {
        guard !busy, !shuttingDown else { return }
        guard !reRegister || (!localOnly && canReRegisterDeviceName) else { return }
        busy = true
        work = Task {
            var startPairing = false
            defer {
                busy = false
                work = nil
                if startPairing { beginPairing(fileReceivingOnly: false) }
            }
            await stop()
            do {
                try Task.checkCancellation()
                var crossDeviceForgetError: (any Error)?
                if localOnly {
                    do { try await crossDevice.forgetLocally() }
                    catch { crossDeviceForgetError = error }
                } else if try await crossDevice.savedDeviceID() != nil {
                    try await crossDevice.unlink()
                }
                if crossDeviceForgetError == nil {
                    crossDeviceEnrollment = nil
                    crossDeviceID = nil
                    deviceInfoRejectedProfiles.remove(.crossDevice)
                    firstCrossDeviceCredentials = nil
                    crossDeviceKeychainReadable = true
                    fileReceivingState = .needsSetup
                    fileReceivingSetupNote = nil
                }
                if localOnly { try await enrollment.forgetLocally() }
                else { try await enrollment.unlink() }
                let removed = activeEnrollment
                activeCredentials = nil
                activeEnrollment = nil
                linked = false
                deviceInfoRejectedProfiles.remove(.phoneLink)
                notifications.removeAll()
                notificationRecovery = NotificationSyncRecovery()
                banners.dismissAll()
                conversations.removeAll()
                messages.removeAll()
                pending.removeAll()
                drafts.removeAll()
                files.removeAll()
                mediaPhotos.removeAll()
                appIcons.removeAll()
                decodedAppIcons.removeAllObjects()
                customNotificationCategories.removeAll()
                customNotificationCategoryOrder.removeAll()
                registeredCategorySignatures.removeAll()
                notificationCategoryEpoch += 1
                loadedNotificationCategories = true
                if Bundle.main.bundleIdentifier != nil { await syncNotificationCategories() }
                savedFile = nil
                savedNotice = nil
                fileNotice = nil
                fileListIssue = nil
                forgetPhoneDetails()
                selectedConversationId = nil
                composing = false
                syncing = false
                syncResult = nil
                setConnection(.idle)
                error = nil
                startPairing = reRegister && !Task.isCancelled
                if let removed {
                    try Phone.clearCachedMessaging(for: removed)
                    try Phone.clearCachedPhotos(for: removed)
                    try Phone.clearCachedPhoneApps(for: removed)
                }
                if let crossDeviceForgetError { throw crossDeviceForgetError }
            } catch {
                if reRegister {
                    if startPairing {
                        Self.connectionLog.error("Could not clear previous registration caches: \(error.localizedDescription, privacy: .public)")
                    } else if !Task.isCancelled {
                        reportActionError(LF("error.unlinkExistingFailed", "Could not unlink the existing connection. %@", error.localizedDescription))
                    }
                } else if localOnly { self.error = error.localizedDescription }
                else { unlinkFailure = error.localizedDescription }
                if linked { launch(nil) }
            }
        }
    }

    func resume() {
        guard linked, !busy, !shuttingDown, !asleep, phone == nil, reconnect == nil else { return }
        launch(nil)
    }

    /// Closes the phone sessions so the phone stops showing this Mac as connected while it sleeps.
    func prepareForSleep() async {
        guard !shuttingDown else { return }
        asleep = true
        let hadSession = phone != nil || reconnect != nil || fileReceivingTask != nil
        guard hadSession else { return }
        Self.connectionLog.notice("Closing phone sessions before system sleep")
        await stop()
        // stop() can race a wake() restart that was already past its guard; resume() is blocked now.
        if link.tone == .connected || link.tone == .working || link == .disconnected {
            setConnection(.sleeping)
        }
        syncing = false
        note(L("diag.macSleep", "Mac sleep: closing phone connection"))
    }

    func didWakeFromSleep() {
        guard asleep else { return }
        asleep = false
        Self.connectionLog.notice("System woke; reopening phone session")
        if link == .sleeping { setConnection(.idle) }
        wake(automatically: true)
    }

    func wake(automatically: Bool = false) {
        guard linked, !busy, !restarting, !shuttingDown, !asleep else { return }
        if automatically, link == .linkToWindowsDisabled || (link == .reconnecting && reconnect != nil) { return }
        restarting = true
        Task {
            defer { restarting = false }
            await stop()
            resume()
        }
    }

    private func stop() async {
        let old = reconnect
        old?.cancel()
        downloadTask?.cancel()
        downloadTask = nil
        fileTransferBusy = false
        let session = phone
        phone = nil
        phoneSessionID = nil
        activeCredentials = nil
        status = nil
        clearFileCatalog()
        deviceDetailsTask?.cancel()
        await stopFileReceiving()
        await session?.close()
        await old?.value
        await deviceDetailsTask?.value
        deviceDetailsTask = nil
        reconnect = nil
    }

    func shutDown() async {
        shuttingDown = true
        pathMonitor.cancel()
        clipboardMonitor?.cancel()
        let pendingWork = work
        pendingWork?.cancel()
        await stop()
        await pendingWork?.value
    }

    private func startFileReceiving(after primary: Phone) {
        guard !shuttingDown, phone === primary, tone == .connected, fileReceivingTask == nil,
              crossDeviceEnrollment != nil else { return }
        fileReceivingTask = Task { [weak self] in await self?.runFileReceiving(after: primary) }
    }

    private func runFileReceiving(after primary: Phone) async {
        defer { fileReceivingTask = nil }
        let delays = [15, 30, 60]
        var retry = 0
        while !Task.isCancelled, phone === primary, tone == .connected {
            if let path = previousPath, path.status != .satisfied {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                continue
            }
            fileReceivingState = .connecting
            var session: Phone?
            do {
                let credentials: SessionCredentials
                if let firstCrossDeviceCredentials {
                    credentials = firstCrossDeviceCredentials
                    self.firstCrossDeviceCredentials = nil
                } else {
                    credentials = try await crossDevice.resume(sharingAuthFrom: activeCredentials)
                }
                try Task.checkCancellation()
                let id = UUID()
                let candidate = try Phone(credentials, displayName: DeviceDisplayNamePreference.currentName) { [weak self] event in
                    await self?.receiveFileReceivingEvent(event, from: id)
                }
                session = candidate
                fileReceivingPhone = candidate
                fileReceivingSessionID = id
                await candidate.updateMacNetwork(previousPath ?? pathMonitor.currentPath)
                _ = try await candidate.connect()
                try Task.checkCancellation()
                async let deviceInfo: Void = syncCrossDeviceInfo(using: credentials)
                _ = try await candidate.establishNano()
                try Task.checkCancellation()
                fileReceivingState = .ready
                Self.connectionLog.log("CrossDevice RelayHub and Nano connected")
                retry = 0
                await deviceInfo
                while await candidate.isConnected, await candidate.isUsingNano {
                    try await Task.sleep(for: .seconds(5))
                }
                try Task.checkCancellation()
                fileReceivingState = .failed(L("fileReceiving.disconnectedRetry", "File receiving disconnected. Retrying automatically."))
                Self.connectionLog.notice("CrossDevice transport closed; retrying")
            } catch {
                if !Task.isCancelled {
                    fileReceivingState = .failed(error.localizedDescription)
                    Self.connectionLog.error("CrossDevice connection failed; retrying: \(error.localizedDescription, privacy: .public)")
                    if case RelayError.http(let status) = error, status == 401 || status == 403 {
                        try? await crossDevice.invalidateDcgToken()
                    }
                }
            }
            fileReceivingSessionID = nil
            fileReceivingPhone = nil
            await session?.close()
            guard !Task.isCancelled, phone === primary else { return }
            let delay = delays[min(retry, delays.count - 1)]
            retry += 1
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }

    private func syncCrossDeviceInfo(using credentials: SessionCredentials) async {
        do {
            try Task.checkCancellation()
            if try await crossDevice.syncDeviceInfoIfNeeded(using: credentials) {
                Self.connectionLog.log("CrossDevice SetDeviceInfo synced with account")
            }
        } catch EnrollmentError.deviceInfoAuthorizationRejected {
            if !Task.isCancelled { deviceInfoRejectedProfiles.insert(.crossDevice) }
        } catch {
            if !Task.isCancelled {
                Self.connectionLog.error("CrossDevice SetDeviceInfo sync failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard ProcessInfo.processInfo.arguments.contains("--diagnose-direct-share"),
              !didDiagnoseDirectShare, !Task.isCancelled else { return }
        didDiagnoseDirectShare = true
        do {
            let devices = try await crossDevice.accountDevices(using: credentials, forceCloud: true)
            guard let own = devices.summaries.first(where: { $0.role == "self" }) else {
                Self.connectionLog.notice("Direct Share registration: device missing from account list")
                return
            }
            let name = (own.registeredDisplayName ?? "").debugDescription
            Self.connectionLog.notice("Direct Share registration: name=\(name, privacy: .public), distinguishedDeviceId present=\(own.hasDistinguishedDeviceID == true, privacy: .public)")
        } catch is CancellationError {
            return
        } catch {
            Self.connectionLog.error("Direct Share registration lookup failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopFileReceiving() async {
        let task = fileReceivingTask
        task?.cancel()
        fileReceivingSessionID = nil
        let session = fileReceivingPhone
        fileReceivingPhone = nil
        if crossDeviceEnrollment != nil { fileReceivingState = .waitingForPhone }
        await session?.close()
        await task?.value
    }

    private func receiveFileReceivingEvent(_ change: NotificationChange, from id: UUID) async {
        guard fileReceivingSessionID == id else { return }
        switch change {
        case .fileShareReceived, .fileShareFailed: await apply(change)
        default: break
        }
    }

    func retryFileReceiving() {
        guard let phone, tone == .connected, crossDeviceEnrollment != nil else { return }
        Task {
            await stopFileReceiving()
            guard self.phone === phone, tone == .connected else { return }
            startFileReceiving(after: phone)
        }
    }

    func retryNano() {
        guard attemptNanoOnReconnect, let phone, link == .relay, !nanoConnecting else { return }
        Task { await connectNano(phone) }
    }

    private func connectNano(_ session: Phone) async {
        guard attemptNanoOnReconnect, phone === session, !nanoConnecting, !Task.isCancelled else { return }
        nanoConnecting = true
        nanoFailure = nil
        defer { if phone === session { nanoConnecting = false } }
        do {
            let directStatus = try await session.establishNano()
            guard phone === session, !Task.isCancelled else { return }
            status = directStatus
            setConnection(.direct)
            note(L("diag.nanoDeviceStatusOk", "Nano /devicestatus direct response verified"))
        } catch {
            guard phone === session, !Task.isCancelled else { return }
            nanoFailure = error.localizedDescription
            note(LF("diag.directFailed", "Direct connection failed: %1$@ [%2$@]", error.localizedDescription, String(describing: error)))
            if Phone.isNanoTrustFailure(error) {
                note(L("diag.deviceAuthProxyHint", "Your phone may have failed to sync the Microsoft DeviceAuthProxy device list."))
            }
        }
    }

    private func monitorNotifications(_ session: Phone, id: UUID) async {
        // Let the initial snapshot and any transport transition finish before checking freshness.
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
        while phoneSessionID == id, !Task.isCancelled {
            do {
                try await session.refreshNotifications()
                guard phoneSessionID == id, !Task.isCancelled else { return }
                notificationRecovery.recordSuccess()
                Self.connectionLog.log("Phone notification refresh succeeded")
            } catch is CancellationError {
                return
            } catch {
                guard phoneSessionID == id, !Task.isCancelled else { return }
                notificationRecovery.recordFailure(recoverable: Phone.isTransportInterruption(error))
                Self.connectionLog.warning("Phone notification refresh failed: \(error.localizedDescription, privacy: .public)")
            }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private func launch(_ first: SessionCredentials?) {
        guard reconnect == nil, !shuttingDown, !asleep else { return }
        if link == .linkToWindowsDisabled { error = nil }
        reconnect = Task { [self] in
            defer { reconnect = nil }
            var credentials = first
            var retry = 0
            var wakeForNotificationRecovery = false
            let delays = [5, 15, 30, 60]
            // A phone copy that arrived just before a session dropped is fetched by the next session.
            var carriedClipboard: PendingClipboard?
            while !Task.isCancelled {
                while !Task.isCancelled, let currentPath = previousPath, currentPath.status != .satisfied {
                    setConnection(.waitingForNetwork)
                    try? await Task.sleep(for: .seconds(2))
                }
                if Task.isCancelled { return }
                if retry > 0 { error = nil }
                setConnection(.connecting)
                do {
                    let current: SessionCredentials
                    if let credentials { current = credentials }
                    else { current = try await enrollment.resume() }
                    credentials = nil
                    try Task.checkCancellation()
                    activeCredentials = current
                    activeEnrollment = current.enrollment
                    let sessionID = UUID()
                    // Phone reads its encrypted caches when it is created; do that off the main thread.
                    let session = try await Task.detached { [weak self] in
                        try Phone(current, displayName: DeviceDisplayNamePreference.currentName) { [weak self] event in
                            await self?.receive(event, from: sessionID)
                        }
                    }.value
                    try Task.checkCancellation()
                    phone = session
                    phoneSessionID = sessionID
                    await session.setClipboardEnabled(clipboardEnabled)
                    nanoConnecting = false
                    nanoFailure = nil
                    await session.updateMacNetwork(previousPath ?? pathMonitor.currentPath)
                    let wakePeer = wakeForNotificationRecovery
                    wakeForNotificationRecovery = false
                    let initialStatus = try await session.connect(wakePeer: wakePeer)
                    let catalog = await session.makeFileCatalog()
                    try Task.checkCancellation()
                    status = initialStatus
                    clearFileCatalog()
                    fileCatalog = catalog
                    files = []
                    filesHaveMore = true
                    fileNotice = nil
                    fileListIssue = nil
                    setConnection(.relay)
                    note(L("diag.relayConnected", "RelayHub connected"))
                    if let pending = carriedClipboard {
                        carriedClipboard = nil
                        await session.resumeClipboard(pending)
                    }
                    startFileReceiving(after: session)
                    let queryDeviceList = attemptNanoOnReconnect || phoneInfo == nil
                    deviceDetailsTask = Task { await self.loadPhoneDetails(credentials: current, session: session, queryDeviceList: queryDeviceList) }
                    error = nil
                    retry = 0
                    do {
                        syncing = true
                        syncResult = nil
                        try await session.synchronize()
                    }
                    catch {
                        self.syncing = false
                        self.syncResult = LF("error.messagesFetchFailed", "Could not fetch messages. %@", error.localizedDescription)
                        self.note(LF("diag.syncRequestFailed", "Sync request failed: %@", error.localizedDescription))
                    }
                    let nano = Task { [weak self] in
                        await self?.connectNano(session)
                        await session.syncPhoneApps()
                    }
                    notificationRecovery.beginSession()
                    let notificationMonitor = Task { [weak self] in
                        await self?.monitorNotifications(session, id: sessionID)
                    }
                    defer {
                        notificationMonitor.cancel()
                        nano.cancel()
                    }
                    let checkMessagingAt = ContinuousClock.now + .seconds(30)
                    var refreshStatusAt = ContinuousClock.now + .seconds(60)
                    var nextNanoRetryAt: ContinuousClock.Instant? = attemptNanoOnReconnect ? .now + .seconds(20) : nil
                    var nanoRetryStep = 0
                    let nanoDelays = [15, 30, 60]
                    var checkedMessaging = false
                    while await session.isConnected {
                        try await Task.sleep(for: .seconds(5))
                        if notificationRecovery.needsReconnect(at: .now),
                           !(await session.isReceivingFiles), await fileReceivingPhone?.isReceivingFiles != true,
                           phoneSessionID == sessionID, !Task.isCancelled,
                           !fileTransferBusy, downloadingAttachmentIDs.isEmpty,
                           notificationRecovery.requestReconnect(at: .now) {
                            wakeForNotificationRecovery = true
                            note(L("diag.notificationSyncTimeout", "No notification sync response: reconnecting phone session"))
                            Self.connectionLog.notice("Reopening phone session after notification refresh failures")
                            setConnection(.reconnecting)
                            break
                        }
                        if link == .direct, !(await session.isUsingNano) {
                            setConnection(.relay)
                            note(L("diag.nanoClosedRelayKept", "Keeping RelayHub connection after Nano closed"))
                            refreshStatusAt = .now
                            if attemptNanoOnReconnect {
                                let delay = nanoDelays[min(nanoRetryStep, nanoDelays.count - 1)]
                                nextNanoRetryAt = .now + .seconds(delay)
                                nanoRetryStep += 1
                            }
                        } else if link == .relay, attemptNanoOnReconnect, !nanoConnecting,
                                  (previousPath?.status ?? .satisfied) == .satisfied {
                            if nextNanoRetryAt == nil {
                                let delay = nanoDelays[min(nanoRetryStep, nanoDelays.count - 1)]
                                nextNanoRetryAt = .now + .seconds(delay)
                            }
                            if let scheduled = nextNanoRetryAt, ContinuousClock.now >= scheduled {
                                await connectNano(session)
                                if link == .direct {
                                    nextNanoRetryAt = nil
                                    nanoRetryStep = 0
                                } else {
                                    let delay = nanoDelays[min(nanoRetryStep, nanoDelays.count - 1)]
                                    nextNanoRetryAt = .now + .seconds(delay)
                                    nanoRetryStep += 1
                                }
                            }
                        } else if !attemptNanoOnReconnect {
                            nextNanoRetryAt = nil
                            nanoRetryStep = 0
                        }
                        if !checkedMessaging, ContinuousClock.now >= checkMessagingAt {
                            checkedMessaging = true
                            await session.reportMissingMessaging()
                        }
                        if ContinuousClock.now >= refreshStatusAt {
                            do {
                                let updated: PhoneStatus
                                do {
                                    updated = try await session.status()
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch {
                                    try await Task.sleep(for: .seconds(2))
                                    updated = try await session.status()
                                }
                                try Task.checkCancellation()
                                status = updated
                                Self.connectionLog.log("Phone status refreshed")
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                Self.connectionLog.error("Phone status refresh failed twice; reconnecting: \(error.localizedDescription, privacy: .public)")
                                note(L("diag.statusCheckTimeout", "No status check response: switching to reconnect"))
                                break
                            }
                            refreshStatusAt = .now + .seconds(30)
                        }
                    }
                    syncing = false
                    if link != .reconnecting { setConnection(.disconnected) }
                } catch is CancellationError {
                    phoneSessionID = nil
                    clearFileCatalog()
                    await phone?.close()
                    phone = nil
                    return
                } catch EnrollmentError.oauth(let code) where ["invalid_grant", "interaction_required", "consent_required"].contains(code) {
                    setConnection(.needsAccount)
                    error = L("error.accountCheckNeeded", "Microsoft account verification is needed. Unlink in Settings and connect again.")
                    syncing = false
                    return
                } catch EnrollmentError.keychain(let status) {
                    phoneSessionID = nil
                    clearFileCatalog()
                    await phone?.close()
                    phone = nil
                    self.status = nil
                    syncing = false
                    error = EnrollmentError.keychain(status).localizedDescription
                    setConnection(.needsKeychain)
                    needsKeychainRetry = true
                    return
                } catch RelayError.linkToWindowsDisabled {
                    note("Dispatcher/Wake HTTP 403 (LTWOff)")
                    error = RelayError.linkToWindowsDisabled.localizedDescription
                    syncing = false
                    setConnection(.linkToWindowsDisabled)
                } catch RelayError.http(let status) where status == 401 || status == 403 {
                    try? await enrollment.invalidateDcgToken()
                    note(LF("diag.tokenExpiredReauth", "Auth token expired; attempting re-authentication (HTTP %@)", String(status)))
                    if retry >= 1 { self.error = RelayError.http(status).localizedDescription }
                    syncing = false
                    setConnection(.reconnecting)
                } catch {
                    note(LF("diag.retryScheduled", "Reconnect retry scheduled: %@", error.localizedDescription))
                    if retry >= 1 { self.error = error.localizedDescription }
                    syncing = false
                    setConnection(.reconnecting)
                }
                phoneSessionID = nil
                deviceDetailsTask?.cancel()
                await stopFileReceiving()
                if let pending = await phone?.takeUnconfirmedClipboard() { carriedClipboard = pending }
                await phone?.close()
                phone = nil
                status = nil
                clearFileCatalog()
                if link == .linkToWindowsDisabled { return }
                let delay = delays[min(retry, delays.count - 1)]
                retryAt = Date.now.addingTimeInterval(Double(delay))
                try? await Task.sleep(for: .seconds(delay))
                retryAt = nil
                retry += 1
            }
        }
    }

    private func receive(_ change: NotificationChange, from sessionID: UUID) async {
        guard phoneSessionID == sessionID else { return }
        await apply(change)
    }

    private func apply(_ change: NotificationChange) async {
        let center = UNUserNotificationCenter.current()
        switch change {
        case let .snapshot(items):
            notifications = items
            if Bundle.main.bundleIdentifier != nil { await syncNotificationCategories() }
        case let .clipboard(content):
            guard clipboardEnabled else { return }
            let pasteboard = NSPasteboard.general
            let image = content.image.flatMap(Self.pasteboardImage)
            guard content.plain != nil || image != nil else { return }
            receivedClipboardHash = content.image.map { SHA256.hash(data: $0) }
                ?? content.plain.map { SHA256.hash(data: Data($0.utf8)) }
            pasteboard.clearContents()
            for (type, data) in image ?? [] { pasteboard.setData(data, forType: type) }
            if let plain = content.plain { pasteboard.setString(plain, forType: .string) }
            if let html = content.html { pasteboard.setString(html, forType: .html) }
            clipboardChange = NSPasteboard.general.changeCount
        case let .removed(id):
            banners.dismiss(id)
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.removeDeliveredNotifications(withIdentifiers: [id])
        case let .posted(item):
            guard notifications.contains(where: { $0.id == item.id }) else { return }
            if useAppBanner {
                banners.show(item, appName: appDisplayName(for: item), icon: appIcon(for: item.packageName))
                return
            }
            let categoryIdentifier = await prepareNotificationCategory(for: item)
            let content = UNMutableNotificationContent()
            content.title = item.title
            let appLabel = item.app.isEmpty
                ? (appIcons[item.packageName]?.appName ?? item.packageName)
                : item.app
            content.subtitle = appLabel
            content.body = notificationPreview(item)
            content.categoryIdentifier = categoryIdentifier
            var attachmentTempURL: URL?
            if let created = makeNotificationAttachment(for: item.packageName) {
                content.attachments = [created.attachment]
                attachmentTempURL = created.tempURL
            }
            do {
                try await center.add(UNNotificationRequest(identifier: item.id, content: content, trigger: nil))
                // A phone removal can arrive while Notification Center accepts the request.
                guard notifications.contains(where: { $0.id == item.id }) else {
                    center.removePendingNotificationRequests(withIdentifiers: [item.id])
                    center.removeDeliveredNotifications(withIdentifiers: [item.id])
                    return
                }
                Self.connectionLog.notice("Live phone notification submitted to Notification Center")
            } catch {
                if let attachmentTempURL { try? FileManager.default.removeItem(at: attachmentTempURL) }
                Self.connectionLog.error("Notification Center did not accept a live phone notification")
            }
        case let .messagingPending(count):
            syncing = true
            syncResult = LF("messages.syncingItems", "Receiving messages (%lld items requested)", Int64(count))
        case let .messagingSnapshot(convs, msgs, complete):
            conversations = convs
            messages = msgs
            syncing = !complete
            if complete { syncResult = nil }
            reconcilePending(with: msgs)
            if selectedConversationId == nil, !composing, let first = convs.first {
                selectedConversationId = first.id
            }
            markVisibleConversationRead()
        case let .messagingSyncFinished(msg):
            syncing = false
            syncResult = msg
            if let msg { note(msg) }
        case let .messageAck(tempId, _):
            if let id = UUID(uuidString: tempId) { setPending(id, .sent) }
        case let .photosSnapshot(items):
            mediaPhotos = items
        case let .appIconsSnapshot(icons):
            appIcons = icons
            decodedAppIcons.removeAllObjects()
        case let .fileShareReceived(files):
            savedFile = files.last
            let notice = showSaved(files, received: true)
            let content = UNMutableNotificationContent()
            content.title = L("fileReceiving.notification.title", "Received File from Phone")
            content.body = LF("fileReceiving.notification.body", "%@\nSaved to Downloads. Click to show in Finder.", notice.title)
            content.userInfo = [Self.revealKey: files.map(\.path)]
            try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        case .fileShareFailed:
            fileNotice = FileNotice(text: L("fileReceiving.receiveFailed", "Could not receive the file shared from your phone."), kind: .error)
        case let .debugEvent(msg):
            syncResult = msg
            note(msg)
        }
    }

    private func clearFileCatalog() {
        fileCatalogLoad?.cancel()
        fileCatalogLoad = nil
        fileCatalog = nil
        filesBusy = false
        loadPhotoPages = false
    }

    func loadFiles(reset: Bool = false, all: Bool = false) {
        guard let catalog = fileCatalog else { return }
        if all { loadPhotoPages = true }
        guard fileCatalogLoad == nil else { return }
        filesBusy = true
        fileNotice = nil
        fileListIssue = nil
        // Both tabs use the same catalog. Switching tabs keeps the current page request alive.
        fileCatalogLoad = Task { await readFilePages(catalog, reset: reset) }
    }

    /// Stops reading further pages; whatever already arrived stays on screen.
    func cancelFileLoad() {
        fileCatalogLoad?.cancel()
    }

    private func readFilePages(_ catalog: PhoneFileCatalog, reset: Bool) async {
        defer {
            if fileCatalog === catalog {
                fileCatalogLoad = nil
                filesBusy = false
                loadPhotoPages = false
            }
        }
        do {
            for page in 0..<32 {
                let snapshot = try await catalog.loadNext(reset: reset && page == 0)
                guard fileCatalog === catalog else { return }
                files = snapshot.files
                filesHaveMore = snapshot.hasMore
                if snapshot.capacityReached {
                    fileNotice = FileNotice(text: L("files.notice.limitReached", "Reached the phone's file list limit."), kind: .info)
                }
                if !snapshot.hasMore || !loadPhotoPages { break }
            }
        } catch is CancellationError {
        } catch {
            guard fileCatalog === catalog else { return }
            let snapshot = await catalog.snapshot
            guard fileCatalog === catalog else { return }
            files = snapshot.files
            filesHaveMore = snapshot.hasMore
            let issue = FileListIssue(partial: !files.isEmpty, detail: error.localizedDescription)
            fileListIssue = issue
            AccessibilityNotification.Announcement(issue.title).post()
        }
    }

    func shareFiles(_ urls: [URL]) -> Bool {
        guard let phone, !fileTransferBusy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        fileTransferBusy = true
        fileNotice = FileNotice(text: L("files.notice.sending", "Sending to phone…"), kind: .info)
        Task { @MainActor in
            defer { fileTransferBusy = false }
            do {
                try await phone.shareFiles(urls)
                guard self.phone === phone else { return }
                fileNotice = FileNotice(text: LF("files.notice.sentCount", "Sent %lld files to your phone.", Int64(urls.count)), kind: .success)
            } catch {
                guard self.phone === phone else { return }
                fileNotice = FileNotice(text: error.localizedDescription, kind: .error)
            }
        }
        return true
    }

    func download(_ file: PhoneFile) {
        download([file])
    }

    func download(_ files: [PhoneFile]) {
        guard let phone, canTransferFiles, !files.isEmpty else { return }
        fileTransferBusy = true
        fileNotice = files.count > 1 ? FileNotice(text: LF("files.notice.downloadingCount", "Downloading %lld files…", Int64(files.count)), kind: .info) : nil
        savedFile = nil
        savedNotice = nil
        downloadTask = Task { @MainActor in
            defer {
                downloadTask = nil
                fileTransferBusy = false
            }
            var downloaded: [URL] = []
            do {
                let directory = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                            appropriateFor: nil, create: true)
                for (index, file) in files.enumerated() {
                    if files.count > 1 {
                        fileNotice = FileNotice(text: LF("files.notice.downloadingProgress", "Downloading (%1$lld/%2$lld): %3$@", Int64(index + 1), Int64(files.count), file.name), kind: .info)
                    }
                    let url = try await phone.download(file, to: directory)
                    guard self.phone === phone else { return }
                    downloaded.append(url)
                    savedFile = url
                }
                fileNotice = nil
                showSaved(downloaded, received: false)
            } catch is CancellationError {
                guard self.phone === phone else { return }
                if !downloaded.isEmpty { showSaved(downloaded, received: false) }
                fileNotice = FileNotice(text: L("files.notice.downloadCancelled", "Download canceled."), kind: .info)
            } catch {
                guard self.phone === phone else { return }
                if !downloaded.isEmpty { showSaved(downloaded, received: false) }
                fileNotice = FileNotice(text: error.localizedDescription, kind: .error)
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    /// userInfo key of a "files received" Mac notification; clicking it reveals these paths.
    nonisolated static let revealKey = "revealPaths"

    /// Says what landed in Downloads, then clears itself so the line never outlives the news.
    @discardableResult
    func showSaved(_ urls: [URL], received: Bool) -> SavedNotice {
        let notice = SavedNotice(urls: urls, received: received)
        savedNotice = notice
        AccessibilityNotification.Announcement("\(notice.title), \(notice.detail)").post()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if self?.savedNotice?.id == notice.id { self?.savedNotice = nil }
        }
        return notice
    }

    /// Setup and failure need a hand on the 파일 tab; the steady state lives in 휴대폰 설정.
    var fileReceivingNeedsAttention: Bool {
        switch fileReceivingState {
        case .needsSetup, .failed: true
        default: fileReceivingSetupNote != nil
        }
    }

    func refreshPhotos() {
        guard let phone else { return }
        Task { await phone.syncMediaInfo() }
        if mediaPhotos.isEmpty, fileCatalog != nil {
            loadFiles(reset: true, all: true)
        }
    }

    func downloadPhoto(_ photo: PhonePhoto) {
        downloadPhotos([photo])
    }

    func copyPhotoToClipboard(_ photo: PhonePhoto) {
        guard let phone, status != nil, !fileTransferBusy else { return }
        copyImageToClipboard(name: photo.name) {
            try await phone.fetchOriginalPhotoData(photo)
        }
    }

    func copyFileImageToClipboard(_ file: PhoneFile) {
        guard let phone, canTransferFiles else { return }
        copyImageToClipboard(name: file.name) {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PhoneLinkMac-Clipboard-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let url = try await phone.download(file, to: tempDir)
            return try Data(contentsOf: url)
        }
    }

    private func copyImageToClipboard(name: String, fetchData: @escaping @Sendable () async throws -> Data) {
        guard let phone, !fileTransferBusy else { return }
        fileTransferBusy = true
        fileNotice = FileNotice(text: LF("photos.notice.copying", "Copying photo: %@", name), kind: .info)
        downloadTask = Task { @MainActor in
            defer {
                downloadTask = nil
                fileTransferBusy = false
            }
            do {
                let data = try await fetchData()
                guard self.phone === phone else { return }
                let forms = await Task.detached(priority: .userInitiated) {
                    Self.pasteboardImage(data)
                }.value
                guard self.phone === phone else { return }
                guard let forms, !forms.isEmpty else {
                    fileNotice = FileNotice(text: LF("photos.notice.copyUnsupported", "Could not copy “%@” as an image.", name), kind: .error)
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                for (type, payload) in forms { pasteboard.setData(payload, forType: type) }
                clipboardChange = NSPasteboard.general.changeCount
                let notice = FileNotice(text: LF("photos.notice.copied", "Copied “%@” to clipboard.", name), kind: .success)
                fileNotice = notice
                AccessibilityNotification.Announcement(notice.text).post()
                Task { [weak model = self] in
                    try? await Task.sleep(for: .seconds(4))
                    if model?.fileNotice == notice { model?.fileNotice = nil }
                }
            } catch is CancellationError {
                guard self.phone === phone else { return }
                fileNotice = FileNotice(text: L("photos.notice.copyCancelled", "Copy canceled."), kind: .info)
            } catch {
                guard self.phone === phone else { return }
                fileNotice = FileNotice(text: error.localizedDescription, kind: .error)
            }
        }
    }

    func downloadPhotos(_ photos: [PhonePhoto]) {
        guard let phone, status != nil, !fileTransferBusy, !photos.isEmpty else { return }
        fileTransferBusy = true
        fileNotice = photos.count > 1 ? FileNotice(text: LF("photos.notice.downloadingCount", "Downloading %lld photos…", Int64(photos.count)), kind: .info) : nil
        savedFile = nil
        savedNotice = nil
        downloadTask = Task { @MainActor in
            defer {
                downloadTask = nil
                fileTransferBusy = false
            }
            var downloaded: [URL] = []
            do {
                let directory = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                            appropriateFor: nil, create: true)
                for (index, photo) in photos.enumerated() {
                    if photos.count > 1 {
                        fileNotice = FileNotice(text: LF("photos.notice.downloadingProgress", "Downloading photo (%1$lld/%2$lld): %3$@", Int64(index + 1), Int64(photos.count), photo.name), kind: .info)
                    }
                    let url = try await phone.downloadOriginalPhoto(photo, to: directory)
                    guard self.phone === phone else { return }
                    downloaded.append(url)
                    savedFile = url
                }
                fileNotice = nil
                showSaved(downloaded, received: false)
            } catch is CancellationError {
                guard self.phone === phone else { return }
                if !downloaded.isEmpty { showSaved(downloaded, received: false) }
                fileNotice = FileNotice(text: L("files.notice.downloadCancelled", "Download canceled."), kind: .info)
            } catch {
                guard self.phone === phone else { return }
                if !downloaded.isEmpty { showSaved(downloaded, received: false) }
                fileNotice = FileNotice(text: error.localizedDescription, kind: .error)
            }
        }
    }

    func requestAllMessages() {
        guard let phone, status != nil else { return }
        syncing = true
        syncResult = L("messages.sync.requestingAll", "Requesting full message history…")
        Task {
            do {
                try await phone.requestAllMessages()
                if self.phone === phone, syncing {
                    syncResult = L("messages.sync.waitingPhone", "Waiting for messages from your phone")
                }
            } catch {
                guard self.phone === phone else { return }
                syncing = false
                syncResult = LF("messages.sync.requestAllFailed", "Full sync request failed: %@", error.localizedDescription)
            }
        }
    }

    func fetchAttachment(for message: PhoneMessage, attachment: PhoneAttachment) {
        guard let phone, status != nil, !downloadingAttachmentIDs.contains(attachment.id) else { return }
        downloadingAttachmentIDs.insert(attachment.id)
        Task {
            defer { downloadingAttachmentIDs.remove(attachment.id) }
            do {
                _ = try await phone.downloadMessageAttachment(message: message, attachment: attachment)
            } catch {
                guard self.phone === phone else { return }
                self.reportActionError(error.localizedDescription)
            }
        }
    }

    func saveAttachment(for message: PhoneMessage, attachment: PhoneAttachment) {
        guard let phone, !downloadingAttachmentIDs.contains(attachment.id) else { return }
        downloadingAttachmentIDs.insert(attachment.id)
        Task {
            defer { downloadingAttachmentIDs.remove(attachment.id) }
            do {
                if attachment.data?.isEmpty ?? true, status == nil {
                    throw RelayError.disconnected
                }
                let directory = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                            appropriateFor: nil, create: true)
                let ext = UTType(mimeType: attachment.contentType)?.preferredFilenameExtension ?? "bin"
                let saved = try await phone.saveMessageAttachment(message: message, attachment: attachment,
                                                                  to: directory, fallbackExtension: ext)
                savedFile = saved
                showSaved([saved], received: false)
            } catch {
                guard self.phone === phone else { return }
                self.reportActionError(error.localizedDescription)
            }
        }
    }

    func selectConversation(_ id: Int64?) {
        selectedConversationId = id
        guard id != nil else { return }
        composing = false
        markSelectedConversationRead()
    }

    func startCompose() {
        pane = .messages
        selectedConversationId = nil
        composing = true
        smsTo = ""
        smsBody = ""
    }

    func markSelectedConversationRead() {
        guard let threadId = selectedConversationId else { return }
        markRead([threadId])
    }

    /// Set by the messages tab: true while its window is the key window.
    @ObservationIgnored var messagesInFront = false

    /// Threads with a read request on the wire, so a snapshot arriving meanwhile does not send another.
    @ObservationIgnored private var markingRead: Set<Int64> = []

    /// Marks threads read on the phone too, one request each; the phone's snapshot then clears the counts.
    private func markRead(_ threadIds: [Int64]) {
        let ids = threadIds.filter { !markingRead.contains($0) }
        guard !ids.isEmpty, let phone else { return }
        markingRead.formUnion(ids)
        Task {
            var failed = 0
            for id in ids {
                do { try await phone.markConversationRead(threadId: id) } catch { failed += 1 }
                markingRead.remove(id)
            }
            if failed > 0 { reportActionError(LF("messages.error.markReadFailed", "Could not mark %lld conversations as read. Check your connection and try again.", Int64(failed))) }
        }
    }

    /// The open conversation counts as read only while someone can actually see it: the window is
    /// in front and the messages tab is showing. Covers the thread restored at launch and messages
    /// that arrive while it is open.
    func markVisibleConversationRead() {
        guard messagesInFront, pane == .messages,
              let id = selectedConversationId,
              conversations.first(where: { $0.id == id })?.unreadCount ?? 0 > 0 else { return }
        markRead([id])
    }

    func markAllConversationsRead() {
        markRead(conversations.filter { $0.unreadCount > 0 }.map(\.id))
    }

    func startCompose(to number: String) {
        startCompose()
        smsTo = number
    }

    private static let privateClipboardTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"
    ]

    /// Decodes the phone's image bytes (PNG, JPEG, WebP, HEIC, …) into the pasteboard forms macOS
    /// apps read: PNG always (input PNG kept byte for byte), plus the original bytes for JPEG and HEIC.
    /// TIFF is left out because an uncompressed photo would take tens of megabytes.
    nonisolated static func pasteboardImage(_ data: Data) -> [(NSPasteboard.PasteboardType, Data)]? {
        guard let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return nil }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return [(.png, data)] }
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        var forms: [(NSPasteboard.PasteboardType, Data)] = [(.png, png)]
        if data.starts(with: [0xFF, 0xD8, 0xFF]) {
            forms.append((NSPasteboard.PasteboardType("public.jpeg"), data))
        } else if data.count > 12, data[4..<8] == Data("ftyp".utf8),
                  ["heic", "heix", "mif1"].contains(String(decoding: data[8..<12], as: UTF8.self)) {
            forms.append((NSPasteboard.PasteboardType("public.heic"), data))
        }
        return forms
    }

    private func checkClipboard() {
        let pasteboard = NSPasteboard.general
        guard clipboardChange != pasteboard.changeCount else { return }
        clipboardChange = pasteboard.changeCount
        // Password managers mark secrets and one-time values so clipboard tools leave them alone.
        let types = pasteboard.types ?? []
        guard !types.contains(where: { Self.privateClipboardTypes.contains($0.rawValue) }) else { return }
        guard clipboardEnabled, status != nil, let phone else { return }
        if let source = Self.outgoingImageSource(pasteboard, types: types) {
            Task.detached(priority: .utility) { [weak self] in
                let image = Self.encodeOutgoingImage(source)
                await self?.publishClipboardImage(image, phone: phone)
            }
            return
        }
        guard let text = pasteboard.string(forType: .string) else { return }
        let hash = SHA256.hash(data: Data(text.utf8))
        guard hash != receivedClipboardHash else { return }
        receivedClipboardHash = nil
        Task { try? await phone.publishClipboard(text) }
    }

    private func publishClipboardImage(_ image: Data?, phone: Phone) async {
        guard let image else {
            Self.connectionLog.log("Mac clipboard image could not be encoded within the size limit")
            return
        }
        guard clipboardEnabled, self.phone === phone else { return }
        guard SHA256.hash(data: image) != receivedClipboardHash else { return }
        receivedClipboardHash = nil
        try? await phone.publishClipboard(ClipboardContent(image: image))
    }

    enum OutgoingImage: Sendable {
        case encoded(Data)
        case convert(Data)
        case file(URL)
    }

    /// Picks an image to send when the pasteboard's preferred (first) type is an image, or an
    /// image file copied in Finder. Apps such as Office also put a picture of copied text on the
    /// pasteboard, but list it after the text, so that copy still goes as text.
    static func outgoingImageSource(_ pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> OutgoingImage? {
        guard let first = types.first else { return nil }
        if first == .fileURL {
            guard let url = (pasteboard.readObjects(forClasses: [NSURL.self],
                                                    options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first,
                  let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) else { return nil }
            return .file(url)
        }
        guard let type = UTType(first.rawValue), type.conforms(to: .image) else { return nil }
        let jpeg = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
        if types.contains(jpeg), let data = pasteboard.data(forType: jpeg) { return .encoded(data) }
        if types.contains(.png), let data = pasteboard.data(forType: .png) { return .encoded(data) }
        return pasteboard.data(forType: first).map(OutgoingImage.convert)
    }

    /// Returns PNG or JPEG bytes no larger than `target` (1 MiB by default, the size the phone
    /// itself scales its clipboard images to). PNG and JPEG input within the target is sent
    /// unchanged. Anything else is decoded with its EXIF orientation applied, kept as PNG when it
    /// has transparency and fits, and otherwise re-encoded as JPEG, scaling down until it fits.
    nonisolated static func encodeOutgoingImage(_ source: OutgoingImage,
                                                target: Int = ClipboardContent.outgoingImageTarget) -> Data? {
        let data: Data
        var passThrough = false
        switch source {
        case let .encoded(bytes):
            data = bytes
            passThrough = true
        case let .convert(bytes):
            data = bytes
        case let .file(url):
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024 * 1024,
                  let bytes = try? Data(contentsOf: url) else { return nil }
            data = bytes
            passThrough = true
        }
        let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let isJPEG = data.starts(with: [0xFF, 0xD8, 0xFF])
        if passThrough, isPNG || isJPEG, data.count <= target { return data }
        guard let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        let hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool ?? false
        var side = max(width, height)
        for _ in 0..<8 {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: side]
            guard let frame = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary) else { return nil }
            if hasAlpha, let png = encode(frame, as: .png), png.count <= target { return png }
            guard let jpeg = encode(frame, as: .jpeg, quality: 0.9) else { return nil }
            if jpeg.count <= target { return jpeg }
            side = Int(Double(side) * (Double(target) / Double(jpeg.count)).squareRoot() * 0.95)
            guard side >= 16 else { return nil }
        }
        return nil
    }

    private nonisolated static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// True for a minute after the phone was asked to ring, so the find-phone control offers to stop it.
    /// The phone does not report when it stops on its own, so this is a best guess, not a state readout.
    var ringing = false
    @ObservationIgnored private var ringReset: Task<Void, Never>?

    func ring(_ start: Bool) {
        ringReset?.cancel()
        ringing = start
        if start {
            ringReset = Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                self?.ringing = false
            }
        }
        Task {
            do { try await phone?.ring(start) } catch {
                if start { self.ringing = false }
                self.reportActionError(error.localizedDescription)
            }
        }
    }

    func appIcon(for packageName: String) -> NSImage? {
        guard !packageName.isEmpty else { return nil }
        let key = packageName as NSString
        if let cached = decodedAppIcons.object(forKey: key) { return cached }
        guard let data = appIcons[packageName]?.iconData, !data.isEmpty,
              let image = NSImage(data: data) else { return nil }
        decodedAppIcons.setObject(image, forKey: key)
        return image
    }

    func appDisplayName(for item: PhoneNotification) -> String {
        if !item.app.isEmpty { return item.app }
        if let name = appIcons[item.packageName]?.appName, !name.isEmpty { return name }
        return item.packageName.isEmpty ? L("common.unknownApp", "Unknown App") : item.packageName
    }

    private func makeNotificationAttachment(for packageName: String) -> (attachment: UNNotificationAttachment, tempURL: URL)? {
        guard !packageName.isEmpty,
              let raw = appIcons[packageName]?.iconData, !raw.isEmpty,
              let png = Self.pngData(from: raw) else { return nil }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("phonelink-notif-\(UUID().uuidString).png")
        do {
            try png.write(to: tempURL, options: .atomic)
            let attachment = try UNNotificationAttachment(
                identifier: "app-icon",
                url: tempURL,
                options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.png.identifier]
            )
            return (attachment, tempURL)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
    }

    private static func pngData(from raw: Data) -> Data? {
        if raw.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return raw }
        guard let image = NSImage(data: raw),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    func syncNotificationCategories(preservingExisting: Bool = false) async {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        if preservingExisting && !loadedNotificationCategories {
            let epoch = notificationCategoryEpoch
            loadedNotificationCategories = true
            let existing = await center.notificationCategories()
            guard epoch == notificationCategoryEpoch else { return }
            for category in existing where category.identifier.hasPrefix(NotificationCategories.customPrefix) {
                rememberCustomCategory(NotificationCategories.refreshingLocalizedActions(category))
            }
        }
        for item in notifications where !item.regularActions.isEmpty {
            rememberCustomCategory(NotificationCategories.category(for: item))
        }
        trimCustomCategories(keeping: Set(notifications.compactMap { $0.regularActions.isEmpty ? nil : NotificationCategories.categoryIdentifier(for: $0) }))
        _ = pushNotificationCategoriesIfNeeded(to: center)
    }

    private func prepareNotificationCategory(for item: PhoneNotification) async -> String {
        guard Bundle.main.bundleIdentifier != nil else {
            return NotificationCategories.categoryIdentifier(for: item)
        }
        let center = UNUserNotificationCenter.current()
        if !loadedNotificationCategories {
            let epoch = notificationCategoryEpoch
            loadedNotificationCategories = true
            let existing = await center.notificationCategories()
            guard epoch == notificationCategoryEpoch else {
                return NotificationCategories.categoryIdentifier(for: item)
            }
            for category in existing where category.identifier.hasPrefix(NotificationCategories.customPrefix) {
                rememberCustomCategory(NotificationCategories.refreshingLocalizedActions(category))
            }
        }
        let category = NotificationCategories.category(for: item)
        if !item.regularActions.isEmpty {
            rememberCustomCategory(category)
            var keep = Set(notifications.compactMap { $0.regularActions.isEmpty ? nil : NotificationCategories.categoryIdentifier(for: $0) })
            keep.insert(category.identifier)
            trimCustomCategories(keeping: keep)
        }
        if pushNotificationCategoriesIfNeeded(to: center) {
            _ = await center.notificationCategories()
        }
        return category.identifier
    }

    private func rememberCustomCategory(_ category: UNNotificationCategory) {
        customNotificationCategories[category.identifier] = category
        customNotificationCategoryOrder.removeAll { $0 == category.identifier }
        customNotificationCategoryOrder.append(category.identifier)
    }

    private func trimCustomCategories(keeping active: Set<String>, limit: Int = 64) {
        while customNotificationCategoryOrder.count > limit {
            guard let victimIndex = customNotificationCategoryOrder.firstIndex(where: { !active.contains($0) }) else { break }
            let removed = customNotificationCategoryOrder.remove(at: victimIndex)
            customNotificationCategories.removeValue(forKey: removed)
        }
    }

    private func pushNotificationCategoriesIfNeeded(to center: UNUserNotificationCenter) -> Bool {
        var all = Set(NotificationCategories.baseCategories)
        all.formUnion(customNotificationCategories.values)
        let signatures = Set(all.map(NotificationCategories.signature(for:)))
        guard signatures != registeredCategorySignatures else { return false }
        registeredCategorySignatures = signatures
        center.setNotificationCategories(all)
        return true
    }

    func notificationAction(_ id: String, reply: String? = nil, actionIndex: Int32? = nil) {
        Task { await performNotificationAction(id, reply: reply, actionIndex: actionIndex, fromNotificationCenter: false) }
    }

    func performNotificationAction(_ id: String, reply: String? = nil, actionIndex: Int32? = nil,
                                   fromNotificationCenter: Bool) async {
        let action = reply != nil ? "reply" : (actionIndex != nil ? "action" : "dismiss")
        let source = fromNotificationCenter ? "Notification Center" : "app"
        guard let phone, status != nil else {
            Self.connectionLog.notice("Phone notification action unavailable: \(action, privacy: .public) from \(source, privacy: .public)")
            reportActionError(L("error.connectPhoneFirst", "Connect to your phone and try again."))
            return
        }
        do {
            try await phone.notificationAction(id: id, reply: reply, actionIndex: actionIndex)
            Self.connectionLog.log("Phone notification action acknowledged: \(action, privacy: .public) from \(source, privacy: .public)")
            if fromNotificationCenter, reply == nil, actionIndex == nil {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
            }
        } catch {
            Self.connectionLog.error("Phone notification action failed: \(action, privacy: .public) from \(source, privacy: .public)")
            self.reportActionError(error.localizedDescription)
        }
    }

    func dismissNotifications(_ ids: [String]) {
        Task {
            for id in ids {
                do { try await phone?.notificationAction(id: id, reply: nil) }
                catch {
                    self.reportActionError(error.localizedDescription)
                    hiddenNotificationIDs.subtract(ids)
                    break
                }
            }
        }
    }

    /// Hides the notifications at once and clears them on the phone after a short undo window.
    func scheduleDismiss(_ ids: [String], fromBanner: Bool = false) {
        flushDismiss()
        guard !ids.isEmpty else { return }
        hiddenNotificationIDs.formUnion(ids)
        let message = ids.count == 1
            ? L("notifications.undo.dismissedOne", "Notification dismissed")
            : LF("notifications.undo.dismissedMany", "Dismissed %lld notifications", Int64(ids.count))
        let note = UndoNote(message: message, ids: ids)
        undoNote = note
        if fromBanner { banners.showUndo(note) }
        undoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.flushDismiss()
        }
    }

    /// Sends a pending clear to the phone now.
    func flushDismiss() {
        undoTask?.cancel()
        undoTask = nil
        banners.showUndo(nil)
        guard let note = undoNote else { return }
        undoNote = nil
        dismissNotifications(note.ids)
    }

    func undoPendingDismiss() {
        undoTask?.cancel()
        undoTask = nil
        banners.showUndo(nil)
        if let note = undoNote { hiddenNotificationIDs.subtract(note.ids) }
        undoNote = nil
    }

    func requestNotificationPermission() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        if notificationStatus == .denied,
           let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)") {
            NSWorkspace.shared.open(url)
            return
        }
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            refreshNotificationStatus()
        }
    }

    func refreshNotificationStatus(requestIfNeeded: Bool = false) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notificationStatus = settings.authorizationStatus
            if requestIfNeeded, settings.authorizationStatus == .notDetermined, !requestedNotificationAuth {
                requestedNotificationAuth = true
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                let updated = await UNUserNotificationCenter.current().notificationSettings()
                notificationStatus = updated.authorizationStatus
            }
        }
    }

    func setLoginItem(_ enabled: Bool) {
        Task {
            do {
                if enabled { try SMAppService.mainApp.register() }
                else { try await SMAppService.mainApp.unregister() }
            } catch { self.reportActionError(error.localizedDescription) }
            loginItem = SMAppService.mainApp.status == .enabled
        }
    }

    // MARK: Sending

    func send(to: String, body: String, threadId: Int64?) {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !recipient.isEmpty else { return }
        let item = PendingSend(threadId: threadId, to: recipient, body: text)
        pending.append(item)
        transmit(item.id)
    }

    func sendNewMessage() {
        send(to: smsTo, body: smsBody, threadId: nil)
        smsBody = ""
    }

    func retry(_ id: UUID) { transmit(id) }
    func discard(_ id: UUID) { pending.removeAll { $0.id == id } }

    private func transmit(_ id: UUID) {
        guard let item = pending.first(where: { $0.id == id }) else { return }
        guard let phone else {
            setPending(id, .failed(L("error.phoneNotConnected", "Not connected to your phone.")))
            return
        }
        setPending(id, .sending)
        Task {
            do {
                try await phone.sendSMS(to: item.to, body: item.body, threadId: item.threadId, tempId: id.uuidString)
                guard pending.first(where: { $0.id == id })?.state == .sending else { return }
                setPending(id, .awaitingConfirmation)
                try await Task.sleep(for: .seconds(30))
                if pending.first(where: { $0.id == id })?.state == .awaitingConfirmation {
                    setPending(id, .unconfirmed)
                }
            } catch is CancellationError {
            } catch {
                guard pending.first(where: { $0.id == id })?.state == .sending else { return }
                if Phone.isUnconfirmedSend(error) {
                    setPending(id, .unconfirmed)
                } else {
                    setPending(id, .failed(error.localizedDescription))
                }
            }
        }
    }

    private func setPending(_ id: UUID, _ state: PendingSend.State) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending[index].state = state
    }

    /// Drops delivered texts once the phone reports its own copy (or after ten minutes).
    private func reconcilePending(with synced: [PhoneMessage]) {
        pending.removeAll { item in
            guard item.state == .sent else { return false }
            if Date().timeIntervalSince(item.date) > 600 { return true }
            return synced.contains {
                $0.isOutgoing && $0.body == item.body
                    && $0.date >= item.date.addingTimeInterval(-300)
                    && (item.threadId == nil || $0.threadId == item.threadId)
            }
        }
    }
}

private enum NotificationCategories {
    static let customPrefix = "PHONE_CUSTOM_"
    static let actionPrefix = "ACTION_"

    static var replyAction: UNTextInputNotificationAction {
        UNTextInputNotificationAction(identifier: "REPLY", title: L("common.reply", "Reply"), options: [],
                                      textInputButtonTitle: L("common.send", "Send"),
                                      textInputPlaceholder: L("common.reply", "Reply"))
    }

    static var dismissAction: UNNotificationAction {
        UNNotificationAction(identifier: "DISMISS", title: L("notification.action.dismissOnPhone", "Dismiss on Phone"))
    }

    static var baseCategories: [UNNotificationCategory] {
        [
            UNNotificationCategory(identifier: "PHONE_REPLY", actions: [replyAction, dismissAction], intentIdentifiers: [],
                                   options: [.customDismissAction]),
            UNNotificationCategory(identifier: "PHONE_NOTIFICATION", actions: [dismissAction], intentIdentifiers: [],
                                   options: [.customDismissAction])
        ]
    }

    static func refreshingLocalizedActions(_ category: UNNotificationCategory) -> UNNotificationCategory {
        let updated = category.actions.map { action -> UNNotificationAction in
            if action.identifier == "REPLY" { return replyAction }
            if action.identifier == "DISMISS" { return dismissAction }
            if PhoneNotification.Action.isMarkReadLabel(action.title) {
                return UNNotificationAction(identifier: action.identifier,
                                            title: L("notification.action.markRead", "Mark as Read"),
                                            options: action.options)
            }
            return action
        }
        return UNNotificationCategory(identifier: category.identifier, actions: updated,
                                      intentIdentifiers: category.intentIdentifiers, options: category.options)
    }

    struct ActionSignature: Hashable {
        let identifier: String
        let title: String
        let options: UInt
        let textInputButtonTitle: String?
        let textInputPlaceholder: String?
    }

    struct CategorySignature: Hashable {
        let identifier: String
        let options: UInt
        let intentIdentifiers: [String]
        let actions: [ActionSignature]
    }

    static func signature(for category: UNNotificationCategory) -> CategorySignature {
        let actions = category.actions.map { action -> ActionSignature in
            let textInput = action as? UNTextInputNotificationAction
            return ActionSignature(
                identifier: action.identifier,
                title: action.title,
                options: action.options.rawValue,
                textInputButtonTitle: textInput?.textInputButtonTitle,
                textInputPlaceholder: textInput?.textInputPlaceholder
            )
        }
        return CategorySignature(
            identifier: category.identifier,
            options: category.options.rawValue,
            intentIdentifiers: category.intentIdentifiers,
            actions: actions
        )
    }

    static func categoryIdentifier(for item: PhoneNotification) -> String {
        let regular = uniqueRegularActions(for: item)
        guard !regular.isEmpty else { return item.canReply ? "PHONE_REPLY" : "PHONE_NOTIFICATION" }
        var input = Data((item.canReply ? "1" : "0").utf8)
        for action in regular {
            input.append(0)
            input.append(contentsOf: "\(action.index):\(action.stableCategoryKey)".utf8)
        }
        let digest = SHA256.hash(data: input).prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(customPrefix)\(digest)"
    }

    static func category(for item: PhoneNotification) -> UNNotificationCategory {
        let regular = uniqueRegularActions(for: item)
        guard !regular.isEmpty else {
            return UNNotificationCategory(identifier: item.canReply ? "PHONE_REPLY" : "PHONE_NOTIFICATION",
                                          actions: item.canReply ? [replyAction, dismissAction] : [dismissAction],
                                          intentIdentifiers: [], options: [.customDismissAction])
        }
        var actions: [UNNotificationAction] = []
        if item.canReply { actions.append(replyAction) }
        for action in regular {
            actions.append(UNNotificationAction(identifier: "\(actionPrefix)\(action.index)", title: action.title, options: []))
        }
        actions.append(dismissAction)
        return UNNotificationCategory(identifier: categoryIdentifier(for: item), actions: actions,
                                      intentIdentifiers: [], options: [.customDismissAction])
    }

    static func actionIndex(from identifier: String) -> Int32? {
        guard identifier.hasPrefix(actionPrefix) else { return nil }
        return Int32(identifier.dropFirst(actionPrefix.count))
    }

    private static func uniqueRegularActions(for item: PhoneNotification) -> [PhoneNotification.Action] {
        var seen: Set<Int32> = []
        var unique: [PhoneNotification.Action] = []
        for action in item.regularActions where seen.insert(action.index).inserted {
            unique.append(action)
            if unique.count == 3 { break }
        }
        return unique
    }
}

/// Runs `willSleep` before the system sleeps and holds sleep until it finishes (up to `limit`).
/// NSWorkspace.willSleepNotification cannot delay sleep, so a socket close sent from it may never
/// leave the Mac; IOKit's power callback lets the close frames go out first.
@MainActor
final class SystemSleepWatcher {
    private static let canSystemSleep: UInt32 = 0xE000_0270
    private static let systemWillSleep: UInt32 = 0xE000_0280
    private static let log = Logger(subsystem: "PhoneLinkMac", category: "sleep")

    private let willSleep: @MainActor () async -> Void
    private let limit: Duration
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0

    init(limit: Duration = .seconds(8), willSleep: @escaping @MainActor () async -> Void) {
        self.willSleep = willSleep
        self.limit = limit
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        rootPort = IORegisterForSystemPower(refcon, &notifyPort, { refcon, _, message, argument in
            guard let refcon else { return }
            let watcher = Unmanaged<SystemSleepWatcher>.fromOpaque(refcon).takeUnretainedValue()
            let id = Int(bitPattern: argument)
            MainActor.assumeIsolated { watcher.handle(message, id: id) }
        }, &notifier)
        if rootPort == 0 {
            Self.log.error("IORegisterForSystemPower failed; sessions stay open across sleep")
        } else if let notifyPort {
            CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(notifyPort).takeUnretainedValue(), .commonModes)
        }
    }

    private func handle(_ message: UInt32, id: Int) {
        switch message {
        case Self.canSystemSleep:
            IOAllowPowerChange(rootPort, id)
        case Self.systemWillSleep:
            let start = ContinuousClock.now
            var allowed = false
            let allow = { [self] in
                guard !allowed else { return }
                allowed = true
                IOAllowPowerChange(rootPort, id)
            }
            let work = Task { @MainActor in
                await willSleep()
                // Give the WebSocket close frames a moment to leave before the network goes down.
                try? await Task.sleep(for: .milliseconds(500))
            }
            Task { @MainActor in
                await work.value
                Self.log.notice("Ready for sleep after \(String(describing: ContinuousClock.now - start), privacy: .public)")
                allow()
            }
            Task { @MainActor [limit] in
                try? await Task.sleep(for: limit)
                if !allowed { Self.log.error("Sleep preparation timed out; allowing sleep") }
                allow()
            }
        default:
            break
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model = Model()
    private var sleepWatcher: SystemSleepWatcher?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard Bundle.main.bundleIdentifier != nil else { model.start(); return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { await model.syncNotificationCategories(preservingExisting: true) }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
                                                           name: NSWorkspace.didWakeNotification, object: nil)
        // Backstop in case didWake is missed; it only acts after a sleep this app saw.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensDidWake),
                                                           name: NSWorkspace.screensDidWakeNotification, object: nil)
        sleepWatcher = SystemSleepWatcher { [weak self] in
            await self?.model.prepareForSleep()
        }
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--authorize-direct-share"), arguments.indices.contains(index + 1) {
            Task {
                await model.importDirectShareAuthorization(from: arguments[index + 1])
                model.start()
            }
        } else {
            model.start()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.refreshNotificationStatus()
        model.contacts.refreshPermission()
        model.markNotificationsSeen()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func didWake() {
        model.didWakeFromSleep()
        model.wake(automatically: true)
    }

    @objc private func screensDidWake() { model.didWakeFromSleep() }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.identifier
        let action = response.actionIdentifier
        let reply = (response as? UNTextInputNotificationResponse)?.userText
        if action == "DISMISS" || action == UNNotificationDismissActionIdentifier {
            guard await model.notifications.contains(where: { $0.id == id }) else { return }
            await model.performNotificationAction(id, fromNotificationCenter: true)
        } else if action == "REPLY", let reply, !reply.isEmpty {
            await model.performNotificationAction(id, reply: reply, fromNotificationCenter: true)
        } else if let actionIndex = NotificationCategories.actionIndex(from: action) {
            await model.performNotificationAction(id, actionIndex: actionIndex, fromNotificationCenter: true)
        } else if action == UNNotificationDefaultActionIdentifier {
            if let paths = response.notification.request.content.userInfo[Model.revealKey] as? [String] {
                await MainActor.run {
                    NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
                }
                return
            }
            await MainActor.run {
                model.pane = .notifications
                NSApp.activate()
            }
        }
    }
}

@main
struct PhoneLinkMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("PhoneLinkMac", id: "phone") { PhoneWindow(model: delegate.model) }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L("menu.newMessage", "New Message")) { delegate.model.startCompose() }
                    .keyboardShortcut("n")
                    .disabled(!delegate.model.linked)
                Button(L("menu.unreadOnly", "Show Unread Only")) {
                    delegate.model.pane = .messages
                    delegate.model.unreadOnly.toggle()
                }
                .keyboardShortcut("u")
                .disabled(!delegate.model.linked)
                // No shortcut: it changes the phone's read state and cannot be undone,
                // and ⇧⌘U sits one modifier away from ⌘U (Show Unread Only).
                Button(L("menu.markAllRead", "Mark All as Read")) { delegate.model.confirmMarkAllRead = true }
                    .disabled(delegate.model.status == nil || delegate.model.unreadTotal == 0)
            }
            CommandGroup(before: .sidebar) {
                Button(Pane.messages.title) { delegate.model.pane = .messages }.keyboardShortcut("1")
                Button(Pane.notifications.title) { delegate.model.pane = .notifications }.keyboardShortcut("2")
                Button(Pane.photos.title) { delegate.model.pane = .photos }.keyboardShortcut("3")
                Button(Pane.files.title) { delegate.model.pane = .files }.keyboardShortcut("4")
                Button(Pane.device.title) { delegate.model.pane = .device }.keyboardShortcut("5")
                Divider()
            }
        }
        MenuBarExtra {
            MenuContent(model: delegate.model)
        } label: {
            MenuBarIcon(model: delegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Shared pieces

/// Decoded thumbnails and message images, so scrolling and state changes do not decode the same
/// bytes again on every view update.
@MainActor
private enum DecodedImages {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 800
        return cache
    }()

    static func image(_ key: String, data: Data) -> NSImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit }
        guard let image = NSImage(data: data) else { return nil }
        cache.setObject(image, forKey: key as NSString)
        return image
    }

    static func thumbnail(of photo: PhonePhoto, data: Data) -> NSImage? {
        image("p\(photo.id)-\(photo.checksum ?? 0)-\(data.count)", data: data)
    }
}

/// Corner radii grow with the surface they round, so a small thing never looks blunter than the
/// panel around it. App icons (22% of their size) and the phone outline keep their own shapes.
/// 8: hover highlights and photo tiles.
private let shapeTile: CGFloat = 8
/// 12: boxes inside a page (pairing code, QR).
private let shapeSmall: CGFloat = 12
/// 16: message surfaces (bubbles, composer) and the notification cards.
private let shapeLarge: CGFloat = 16
/// 20: panels that float over everything (photo preview, notification banner).
private let shapePanel: CGFloat = 20

/// The colours the system has no role for. Everything else uses the system's own styles
/// (.primary, .secondary, .fill, the accent), so the app follows light, dark and contrast settings.
private enum Palette {
    static let success = Color.green
    static let working = Color.orange
    static let warning = Color.orange
    static let error = Color.red
    /// Text and glyphs on the accent: sent bubbles, unread counts.
    static let onAccent = Color.white
    /// The phone outline around a wallpaper.
    static let bezel = Color(white: 0.09)
    static let bezelEdge = Color.white.opacity(0.22)
    /// A QR code needs a light quiet zone in either appearance.
    static let qrPaper = Color.white
    /// Behind a full-size image in a preview sheet.
    static let imageBackdrop = Color.black.opacity(0.88)
    /// A glyph drawn over a photo, and the disc that keeps it legible.
    static let overlayGlyph = Color.white
    static let overlayGlyphBase = Color.black.opacity(0.55)
    static let overlayGlyphBaseSoft = Color.black.opacity(0.45)
    /// The hairline around controls that float over everything.
    static let floatingEdge = Color.white.opacity(0.18)
    static let shadow = Color.black
    /// The keyboard focus ring: solid accent, 3:1 or better on the window in both appearances.
    static let focusRing = Color.accentColor
    /// Links inside a received bubble. The plain link blue sits near 3:1 on the bubble's fill,
    /// so it is lifted toward white in dark mode and toward black in light mode (about 5:1).
    static let linkOnBubble = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor.linkColor.blended(withFraction: dark ? 0.3 : 0.25, of: dark ? .white : .black)
            ?? NSColor.linkColor
    })
}

/// Where the keyboard is, on a button whose own look has no focus ring: rows, tiles, glyphs
/// over photos, the banner pills. A FocusState drives it, because the focus environment value
/// never reaches a custom ButtonStyle's body on macOS. The ring appears at once, just outside
/// the button's shape.
private enum FocusOutline { case rounded(CGFloat), circle, capsule }

private struct FocusRing: ViewModifier {
    let outline: FocusOutline
    /// A focus state the view already keeps for itself; the ring follows it instead of its own.
    var external: FocusState<Bool>.Binding?
    @FocusState private var own: Bool

    func body(content: Content) -> some View {
        let isFocused = external?.wrappedValue ?? own
        Group {
            if let external { content.focused(external) } else { content.focused($own) }
        }
        .focusEffectDisabled()
        .overlay {
            ring
                .padding(-3)
                .opacity(isFocused ? 1 : 0)
                .animation(nil, value: isFocused)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var ring: some View {
        switch outline {
        case .rounded(let radius):
            RoundedRectangle(cornerRadius: radius + 3, style: .continuous).strokeBorder(Palette.focusRing, lineWidth: 2.5)
        case .circle:
            Circle().strokeBorder(Palette.focusRing, lineWidth: 2.5)
        case .capsule:
            Capsule().strokeBorder(Palette.focusRing, lineWidth: 2.5)
        }
    }
}

/// No chrome; a press dims the label.
private struct PressDimButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private extension View {
    func focusRing(_ outline: FocusOutline, focus: FocusState<Bool>.Binding? = nil) -> some View {
        modifier(FocusRing(outline: outline, external: focus))
    }

    func focusRingButton(_ outline: FocusOutline = .rounded(shapeTile), focus: FocusState<Bool>.Binding? = nil) -> some View {
        buttonStyle(PressDimButtonStyle()).focusRing(outline, focus: focus)
    }
}

/// Apple's minimum hit area for a macOS control.
private let minimumHit: CGFloat = 20

/// An icon-only button. The symbol alone would only be clickable across its own few points, so
/// the label is padded to the 20pt minimum. Every ✕ in a row or bar is one of these.
private struct IconButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .imageScale(.medium)
                .frame(minWidth: minimumHit, minHeight: minimumHit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        // The system ring is drawn at partial strength; this one is solid.
        .focusRing(.rounded(4))
        .help(title)
        .accessibilityLabel(title)
    }
}

/// The ✕ that dismisses a notice bar.
private struct CloseButton: View {
    var title = L("common.close", "Close")
    let action: () -> Void

    var body: some View {
        IconButton(title: title, systemImage: "xmark", action: action)
            .foregroundStyle(.secondary)
    }
}

/// Text-only actions inside rows and bars (더 보기, 중지, 다시 시도). Accent-colored text the way
/// Apple's own inline actions look, padded to the 20pt minimum; the blue link style is for web links.
private struct TextAction: View {
    let title: String
    var tint: Color = .accentColor
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(tint)
                .opacity(isEnabled ? 1 : 0.45)
                .frame(minHeight: minimumHit)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .focusRing(.rounded(4))
    }
}

/// One look for every strip above or below a list: errors, hints, progress, saved files, undo.
/// Callout text, small controls, 12pt sides and 8pt top and bottom, bar material, a hairline
/// on the side that meets the content.
private struct NoticeBar: ViewModifier {
    var edge: VerticalEdge = .top
    var tint: Color?

    func body(content: Content) -> some View {
        content
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .background { if let tint { tint.opacity(0.18) } }
            .background(.bar)
            .overlay(alignment: edge == .top ? .bottom : .top) { Divider() }
    }
}

private extension View {
    func noticeBar(edge: VerticalEdge = .top, tint: Color? = nil) -> some View {
        modifier(NoticeBar(edge: edge, tint: tint))
    }
}

/// The caution triangle in Apple's own colors, the same wherever something needs attention.
private struct WarningIcon: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .symbolRenderingMode(.multicolor)
            .accessibilityHidden(true)
    }
}

/// Outgoing bubbles and the send button use the system accent, darkened a little so the
/// white text keeps its contrast on the default blue.
private let sentBubble = Color.accentColor.mix(with: Palette.shadow, by: 0.2)

/// Sent bubbles are accent-colored; received ones use the system fill so they match light and dark.
private func bubbleFill(_ outgoing: Bool) -> AnyShapeStyle {
    outgoing ? AnyShapeStyle(sentBubble) : AnyShapeStyle(.fill)
}

private func timeText(_ date: Date) -> String {
    date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: .autoupdatingCurrent))
}

/// Today shows the time, yesterday says so, anything older shows the date.
private func listDate(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return timeText(date) }
    if calendar.isDateInYesterday(date) { return L("date.yesterday", "Yesterday") }
    if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
        return date.formatted(.dateTime.month().day().locale(.autoupdatingCurrent))
    }
    return date.formatted(.dateTime.year().month().day().locale(.autoupdatingCurrent))
}

/// Notifications keep the time on older days so a stale one is not mistaken for today's.
private func notificationDate(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return timeText(date) }
    return LF("date.dayWithTime", "%1$@ %2$@", listDate(date), timeText(date))
}

private func dayHeading(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return L("date.today", "Today") }
    if calendar.isDateInYesterday(date) { return L("date.yesterday", "Yesterday") }
    return date.formatted(.dateTime.year().month().day().weekday(.wide).locale(.autoupdatingCurrent))
}

@MainActor private func title(of conversation: PhoneConversation, contacts: ContactBook) -> String {
    let names = conversation.addresses.map { contacts.name(for: $0) ?? formattedPhoneNumber($0) }.joined(separator: ", ")
    return names.isEmpty ? L("messages.unknownRecipient", "Unknown Recipient") : names
}

/// Groups a bare number the way people read it: 02-123-4567, 010-1234-5678, 1544-0000,
/// +1 202-555-0100. Sender names ("Apple", "Example") and shapes it does not know pass through.
private func formattedPhoneNumber(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty,
          trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || "+- ()".contains($0)) }) else { return raw }
    let digits = trimmed.filter(\.isNumber)
    func group(_ s: String, _ sizes: [Int]) -> String {
        var parts: [String] = []
        var rest = Substring(s)
        for size in sizes { parts.append(String(rest.prefix(size))); rest = rest.dropFirst(size) }
        return parts.joined(separator: "-")
    }
    func domestic(_ d: String) -> String? {
        let n = d.count
        if d.hasPrefix("02") {
            if n == 9 { return group(d, [2, 3, 4]) }
            if n == 10 { return group(d, [2, 4, 4]) }
            return nil
        }
        if d.hasPrefix("0") {
            if n == 10 { return group(d, [3, 3, 4]) }
            if n == 11 { return group(d, [3, 4, 4]) }
            if n == 12, d.hasPrefix("050") { return group(d, [4, 4, 4]) }
            return nil
        }
        if n == 8, let first = d.first, first == "1" { return group(d, [4, 4]) }
        return nil
    }
    if trimmed.hasPrefix("+") {
        if digits.hasPrefix("82"), let local = domestic("0" + digits.dropFirst(2)) { return local }
        if digits.hasPrefix("1"), digits.count == 11 { return "+1 " + group(String(digits.dropFirst()), [3, 3, 4]) }
        return trimmed
    }
    return domestic(digits) ?? raw
}

private let carrierTags = ["[Web발신]", "[web발신]", "[WEB발신]", "[국제발신]", "[해외발신]", "[국외발신]"]

/// Conversation-list preview: carrier tags dropped (international ones come back as a badge)
/// and line breaks folded so two lines show two lines of message, not a tag and a blank.
private func listPreview(_ body: String) -> String {
    var text = body
    for tag in carrierTags { text = text.replacingOccurrences(of: tag, with: " ") }
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// Message and notification text with web addresses and phone numbers made clickable. Numbers
/// open a new message to them (handled by the window's openURL action), not FaceTime.
private func linkified(_ text: String) -> AttributedString {
    var result = AttributedString(text)
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue
                                             | NSTextCheckingResult.CheckingType.phoneNumber.rawValue) else { return result }
    let ns = text as NSString
    for match in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        guard let range = Range(match.range, in: text),
              let lower = AttributedString.Index(range.lowerBound, within: result),
              let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
        if let url = match.url, url.scheme?.hasPrefix("http") == true {
            result[lower..<upper].link = url
        } else if let number = match.phoneNumber {
            let digits = number.filter { $0.isNumber || $0 == "+" }
            if digits.count >= 7, let url = URL(string: "phonelink-compose:\(digits)") {
                result[lower..<upper].link = url
            }
        }
    }
    return result
}

private func isInternationalSender(_ body: String) -> Bool {
    body.contains("[국제발신]") || body.contains("[해외발신]") || body.contains("[국외발신]")
}

private extension ConnectionTone {
    var color: Color {
        switch self {
        case .idle: .secondary
        case .working: Palette.working
        case .connected: Palette.success
        case .problem: Palette.error
        }
    }
}

/// Menu bar icon: the phone, struck through while the link is down, with a dot for notifications
/// that arrived since the menu was last opened.
private struct MenuBarIcon: View {
    let model: Model
    var body: some View {
        Image(nsImage: menuBarImage(connected: model.tone == .connected, badge: model.hasNewNotifications))
            .accessibilityLabel("PhoneLinkMac")
    }
}

private func menuBarImage(connected: Bool, badge: Bool) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
    let symbol = NSImage(systemSymbolName: connected ? "iphone" : "iphone.slash", accessibilityDescription: nil)?
        .withSymbolConfiguration(config)
    let size = NSSize(width: 20, height: 18)
    let image = NSImage(size: size, flipped: false) { rect in
        if let symbol {
            let origin = NSPoint(x: (rect.width - symbol.size.width) / 2 - (badge ? 1.5 : 0), y: (rect.height - symbol.size.height) / 2)
            symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
        }
        if badge {
            // Cut a gap around the dot so it reads against the phone outline.
            let dot = NSRect(x: rect.maxX - 8, y: rect.maxY - 8, width: 6.5, height: 6.5)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill() // Template image: only the alpha is drawn.
            NSBezierPath(ovalIn: dot).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

/// The menu bar popover: which phone, whether it is connected, and what just came in.
private struct MenuContent: View {
    let model: Model
    @Environment(\.openWindow) private var openWindow

    private var recent: [PhoneNotification] {
        Array(model.visibleNotifications.sorted { $0.posted > $1.posted }.prefix(4))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.linked {
                if model.unreadTotal > 0 {
                    MenuRowButton { open(.messages) } label: {
                        HStack {
                            Image(systemName: "message.fill").foregroundStyle(Color.accentColor).frame(width: 28)
                            Text(L("menubar.unreadMessages", "Unread Messages"))
                            Spacer()
                            Text("\(model.unreadTotal)").foregroundStyle(.secondary).monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                    }
                    .padding(6)
                    Divider()
                }
                notifications
                Divider()
                findPhone
            } else {
                Text(L("menubar.openToConnect", "Open the window to connect your phone."))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            Divider()
            HStack {
                Button(L("menubar.openWindow", "Open Window")) { open(model.pane ?? .messages) }
                Spacer()
                Button(L("menubar.quit", "Quit")) { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 340)
        .onAppear { model.markNotificationsSeen() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            WallpaperThumb(image: model.lockWallpaper ?? model.homeWallpaper, width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.phoneInfo?.name ?? L("common.androidPhone", "Android Phone")).font(.headline).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(model.tone.color).frame(width: 7, height: 7)
                    Text(model.connectionLabel).padding(.trailing, 6)
                    if let battery = model.status?.battery {
                        Image(systemName: model.status?.charging == true ? "battery.100percent.bolt" : "battery.100percent",
                              variableValue: model.status?.charging == true ? nil : Double(battery) / 100)
                        Text("\(battery)%").monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
            if model.linked, model.tone != .connected {
                Button(L("common.reconnect", "Reconnect")) { model.wake() }.disabled(model.busy)
            }
        }
        .padding(14)
        .accessibilityElement(children: .combine)
    }

    private var notifications: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(L("menubar.recentNotifications", "Recent Notifications")).font(.subheadline.weight(.semibold))
                Spacer()
                if !model.visibleNotifications.isEmpty {
                    Button(LF("menubar.viewAllCount", "View All (%lld)", Int64(model.visibleNotifications.count))) { open(.notifications) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 2)
            if recent.isEmpty {
                Text(L("menubar.noNewNotifications", "No new notifications."))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            } else {
                ForEach(recent) { item in
                    MenuNotificationRow(model: model, item: item) {
                        model.highlightedNotificationID = item.id
                        open(.notifications)
                    }
                }
            }
        }
        .padding(6)
    }

    private var findPhone: some View {
        HStack(spacing: 8) {
            Text(L("menubar.findPhone", "Find My Phone"))
            Spacer()
            RingButton(model: model)
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func open(_ pane: Pane) {
        model.pane = pane
        openWindow(id: "phone")
        NSApp.activate()
    }
}

/// A full-width row with a soft highlight under the pointer, like a menu item.
private struct MenuRowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .focusRingButton()
        .background { if hovering { RoundedRectangle(cornerRadius: shapeTile, style: .continuous).fill(.fill) } }
        .onHover { hovering = $0 }
    }
}

private struct MenuNotificationRow: View {
    let model: Model
    let item: PhoneNotification
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Button(action: open) {
                HStack(alignment: .top, spacing: 10) {
                    AppIconView(packageName: item.packageName, image: model.appIcon(for: item.packageName), size: 28,
                                name: model.appDisplayName(for: item))
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(notificationTitle(item)).fontWeight(.semibold).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(notificationDate(item.posted)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        let body = notificationPreview(item)
                        if !body.isEmpty {
                            Text(body).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .focusRingButton()
            if hovering, model.status != nil {
                IconButton(title: L("common.clear", "Clear"), systemImage: "xmark") {
                    model.scheduleDismiss([item.id], fromBanner: true)
                }
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background { if hovering { RoundedRectangle(cornerRadius: shapeTile, style: .continuous).fill(.fill) } }
        .onHover { hovering = $0 }
    }
}

// MARK: - Window

enum Pane: Hashable {
    case messages, notifications, photos, files, device
    var title: String {
        switch self {
        case .messages: L("tab.messages", "Messages")
        case .notifications: L("tab.notifications", "Notifications")
        case .photos: L("tab.photos", "Photos")
        case .files: L("tab.files", "Files")
        case .device: L("tab.settings", "Settings")
        }
    }
}

private struct PhoneWindow: View {
    @Bindable var model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if model.needsKeychainRetry { keychainRetry }
            else if model.linked { main }
            else { SetupView(model: model) }
        }
        .frame(minWidth: 820, minHeight: 540)
        .sheet(isPresented: Binding(
            get: { model.deviceNamePrompt != nil || model.pairingStep != nil },
            set: { presented in
                guard !presented else { return }
                if model.deviceNamePrompt != nil { model.cancelDeviceNamePrompt() }
                else { model.cancelPairing() }
            }
        )) {
            Group {
                if let prompt = model.deviceNamePrompt {
                    DeviceNameSheet(model: model, prompt: prompt)
                } else {
                    PairingSheet(model: model)
                }
            }
            .interactiveDismissDisabled()
        }
        .alert(
            model.linked
                ? (model.phoneInfo.map { LF("alert.unlink.titleNamed", "Unlink %@?", $0.name) } ?? L("alert.unlink.titleUnnamed", "Unlink Phone?"))
                : L("alert.unlink.titlePrevious", "Clear previous connection info?"),
            isPresented: $model.confirmUnlink
        ) {
            Button(model.linked ? L("alert.unlink.action", "Unlink") : L("common.clear", "Clear"), role: .destructive) { model.unlink(localOnly: !model.linked) }
            Button(L("common.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(model.linked
                 ? L("alert.unlink.messageLinked", "This disconnects messages, notifications, and file receiving. You'll need to approve a QR code to connect again.")
                 : L("alert.unlink.messagePrevious", "This removes the saved connection info from this Mac."))
        }
        .alert(L("alert.unlinkFailed.title", "Could Not Confirm Unlink"), isPresented: Binding(get: { model.unlinkFailure != nil }, set: { if !$0 { model.unlinkFailure = nil } })) {
            Button(L("alert.unlinkFailed.localOnly", "Remove from This Mac Only"), role: .destructive) { model.unlink(localOnly: true) }
            Button(L("common.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(LF("alert.unlinkFailed.message", "%@\n\nYou can still remove the saved connection info from this Mac. This Mac may remain listed in your Microsoft account's device list.", model.unlinkFailure ?? ""))
        }
        .confirmationDialog(
            LF("messages.confirmMarkAllRead.title", "Mark %lld unread conversations as read?", Int64(model.unreadConversationCount)),
            isPresented: $model.confirmMarkAllRead,
            titleVisibility: .visible
        ) {
            Button(L("menu.markAllRead", "Mark All as Read")) { model.markAllConversationsRead() }
            Button(L("common.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("alert.markAllRead.message", "Conversations will also be marked as read on your phone. This cannot be undone."))
        }
    }

    private var keychainRetry: some View {
        ContentUnavailableView {
            Label(L("keychain.error.title", "Could Not Access Keychain"), systemImage: "lock.slash")
        } description: {
            Text(model.error ?? L("keychain.error.fallback", "Could not read saved connection info."))
                .textSelection(.enabled)
        } actions: {
            Button(L("keychain.error.retry", "Check Again")) { model.loadEnrollment() }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy)
        }
    }

    private var main: some View {
        NavigationSplitView {
            List(selection: $model.pane) {
                Label(Pane.messages.title, systemImage: "message").badge(model.unreadTotal).tag(Pane.messages)
                Label(Pane.notifications.title, systemImage: "bell").badge(model.unseenNotificationCount).tag(Pane.notifications)
                Label(Pane.photos.title, systemImage: "photo.on.rectangle").tag(Pane.photos)
                Label(Pane.files.title, systemImage: "folder").tag(Pane.files)
                Label(Pane.device.title, systemImage: "gearshape").tag(Pane.device)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
            .safeAreaInset(edge: .top, spacing: 0) { PhoneIdentity(model: model) }
        } detail: {
            VStack(spacing: 0) {
                // While a retry is under way the status chip already says so; the reason is in its tooltip.
                if let error = model.error, model.tone != .working {
                    ErrorBanner(model: model, message: error, offersReconnect: true) { model.error = nil }
                }
                if let notice = model.actionError {
                    ErrorBanner(model: model, message: notice, offersReconnect: false) { model.clearActionError() }
                        .onHover { model.setActionErrorPaused($0) }
                }
                if let notice = model.savedNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.success)
                            .accessibilityHidden(true)
                        Text(notice.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(notice.detail).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 8)
                        Button(L("common.showInFinder", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting(notice.urls) }
                        CloseButton { model.savedNotice = nil }
                    }
                    .noticeBar()
                    .accessibilityElement(children: .contain)
                }
                Group {
                    switch model.pane ?? .messages {
                    case .messages: MessagesView(model: model)
                    case .notifications: NotificationsView(model: model)
                    case .photos: PhoneFilesView(model: model, photos: true)
                    case .files: PhoneFilesView(model: model, photos: false)
                    case .device: DeviceView(model: model)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let note = model.undoNote {
                    HStack(spacing: 8) {
                        Text(note.message)
                        Spacer(minLength: 8)
                        Button(L("common.undo", "Undo")) { model.undoPendingDismiss() }
                    }
                    .noticeBar(edge: .bottom)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: model.undoNote)
            .navigationTitle((model.pane ?? .messages).title)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "phonelink-compose" else { return .systemAction }
                model.startCompose(to: String(url.absoluteString.dropFirst("phonelink-compose:".count)))
                return .handled
            })
            .toolbar {
                ToolbarItem(placement: .status) { StatusChip(model: model) }
            }
        }
    }
}

/// A phone-shaped crop of a wallpaper. Falls back to a plain phone glyph until one arrives.
private struct WallpaperThumb: View {
    let image: NSImage?
    let width: CGFloat

    var body: some View {
        let height = width * 2.1
        let radius = width * 0.2
        let bezel = max(1.5, width * 0.035)
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "iphone").font(.system(size: width * 0.45)).foregroundStyle(.secondary)
            }
        }
        .frame(width: width - bezel * 2, height: height - bezel * 2)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: radius - bezel, style: .continuous))
        .padding(bezel)
        .background(Palette.bezel, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Palette.bezelEdge, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// Who the Mac is linked to, at the top of the sidebar.
private struct PhoneIdentity: View {
    let model: Model

    var body: some View {
        HStack(spacing: 10) {
            WallpaperThumb(image: model.lockWallpaper ?? model.homeWallpaper, width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.phoneInfo?.name ?? L("common.androidPhone", "Android Phone"))
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                if let modelName = model.phoneInfo?.model, !(model.phoneInfo?.name.contains(modelName) ?? false) {
                    Text(modelName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

/// The phone on the 휴대폰 tab: both wallpapers beside its name, then how it is doing right now
/// (connection, battery, network) and the one thing people do here: make it ring.
private struct PhoneHero: View {
    let model: Model

    private var details: [String] {
        guard let info = model.phoneInfo else { return [] }
        let shownModel = info.name.contains(info.model ?? "\u{0}") ? nil : info.model
        return [shownModel, info.osVersion.map { "Android \($0)" }].compactMap { $0 }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 22) {
            HStack(alignment: .top, spacing: 14) {
                if model.homeWallpaper == nil && model.lockWallpaper == nil {
                    WallpaperThumb(image: nil, width: 92)
                }
                if let home = model.homeWallpaper { WallpaperThumb(image: home, width: 92) }
                if let lock = model.lockWallpaper { WallpaperThumb(image: lock, width: 92) }
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.phoneInfo?.name ?? L("common.androidPhone", "Android Phone")).font(.title2.weight(.semibold))
                    if !details.isEmpty {
                        HStack(spacing: 12) {
                            ForEach(details, id: \.self) { Text($0) }
                        }
                        .foregroundStyle(.secondary)
                    }
                    if let note = model.wallpaperNote {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                statusRow
            }
            Spacer(minLength: 16)
            // The one action on this card sits where the eye ends, like an account header's button.
            findRow
                .controlSize(.large)
        }
        .padding(.vertical, 8)
    }

    /// Connection and battery already sit in the toolbar chip above; this row adds only what
    /// the chip does not say: how the phone itself is online.
    @ViewBuilder private var statusRow: some View {
        if let network = model.status?.network {
            HStack(spacing: 16) {
                HStack(spacing: 5) {
                    Image(systemName: model.status?.wifi == true ? "wifi" : "antenna.radiowaves.left.and.right")
                    Text(network.title)
                }
                if model.status?.metered == true {
                    Text(L("phone.meteredNetwork", "Metered network")).font(.caption)
                }
                // The chip says whether the Mac is connected; this says by which route.
                if model.link == .direct || model.link == .relay {
                    HStack(spacing: 5) {
                        Image(systemName: model.link == .direct ? "link" : "cloud")
                        Text(model.link == .direct ? L("connection.direct", "Direct Connection") : L("connection.relay", "Relay Connection"))
                    }
                    .help(model.link == .direct ? L("connection.direct.help", "Your Mac and phone are connected directly")
                          : L("connection.relay.help", "Connected through Microsoft's relay server. Sending files requires a direct connection"))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
        }
    }

    private var findRow: some View {
        RingButton(model: model)
    }
}

/// Find-phone as one control: it rings, then offers to stop for the minute the phone is
/// likely still ringing. Used on the phone tab and in the menu bar.
private struct RingButton: View {
    let model: Model

    var body: some View {
        Button {
            model.ring(!model.ringing)
        } label: {
            Label(model.ringing ? L("phone.ring.stop", "Stop Ringing") : L("phone.ring.start", "Ring Phone"),
                  systemImage: model.ringing ? "bell.slash" : "bell.and.waves.left.and.right")
        }
        .disabled(model.status == nil)
        .help(model.status == nil ? L("phone.ring.helpDisconnected", "Available when connected to your phone")
              : model.ringing ? L("phone.ring.helpStop", "Stop ringing your phone") : L("phone.ring.helpStart", "Play a sound so you can find your phone"))
    }
}

/// The phone's connection at a glance, always in the toolbar. On relay it opens a popover
/// explaining what works now and offering direct connection; when down it counts down and retries.
private struct StatusChip: View {
    let model: Model
    @State private var showRelayInfo = false

    var body: some View {
        if model.link == .direct {
            chip
        } else if model.link == .relay {
            Button { showRelayInfo.toggle() } label: {
                HStack(spacing: 4) {
                    chip
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(LF("connection.chip.relayAccessibility", "%@, view connection info", model.connectionLabel))
            .popover(isPresented: $showRelayInfo, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("connection.relayInfo.title", "Using Relay Connection")).font(.headline)
                    Text(L("connection.relayInfo.body", "Messages, notifications, and downloading recent photos work right away. File transfers, downloading photos from Files, and receiving clipboard items from your phone require a direct connection."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let reason = model.nanoFailure {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack {
                        if !model.attemptNanoOnReconnect {
                            Button(L("connection.direct.enable", "Enable Direct Connection")) {
                                model.attemptNanoOnReconnect = true
                                showRelayInfo = false
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button(model.nanoConnecting ? L("connection.direct.connecting", "Connecting Directly…") : L("connection.direct.retry", "Retry Direct Connection")) {
                                model.retryNano()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.nanoConnecting)
                        }
                        Spacer()
                        Button(L("common.close", "Close")) { showRelayInfo = false }
                    }
                    .controlSize(.small)
                }
                .padding(14)
                .frame(width: 320)
            }
        } else {
            Button { model.wake() } label: {
                HStack(spacing: 4) {
                    chip
                    Image(systemName: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.busy)
            .help(([L("connection.chip.reconnectHelp", "Reconnect Now")] + (model.error.map { [$0] } ?? [])).joined(separator: "\n"))
            .accessibilityLabel(LF("connection.chip.reconnectAccessibility", "%@, reconnect now", model.connectionLabel))
        }
    }

    private var chip: some View {
        HStack(spacing: 8) {
            Circle().fill(model.tone.color).frame(width: 8, height: 8)
            statusText
            if let battery = model.status?.battery {
                Divider().frame(height: 12)
                HStack(spacing: 3) {
                    if model.status?.charging == true {
                        Image(systemName: "battery.100percent.bolt").foregroundStyle(Palette.success)
                    } else {
                        Image(systemName: "battery.100percent", variableValue: Double(battery) / 100)
                    }
                    Text("\(battery)%").monospacedDigit()
                }
            }
        }
        .font(.callout)
        .fixedSize()
        .padding(.horizontal, 6)
        // Combine first, then attach the tooltip once; the other order copied it onto every child.
        .accessibilityElement(children: .combine)
        .help([model.phoneInfo?.name, model.connection == model.connectionLabel ? nil : model.connection]
            .compactMap { $0 }.joined(separator: "\n"))
    }

    @ViewBuilder private var statusText: some View {
        if let retryAt = model.retryAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(retryAt.timeIntervalSince(context.date).rounded(.up)))
                Text(LF("connection.retryingIn", "%1$@, retrying in %2$lld seconds", model.connectionLabel, Int64(left)))
            }
        } else {
            Text(model.connectionLabel)
        }
    }
}

private struct ErrorBanner: View {
    let model: Model
    let message: String
    let offersReconnect: Bool
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            WarningIcon()
            Text(message)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if offersReconnect, model.linked, model.status == nil {
                Button(L("common.reconnect", "Reconnect")) { model.wake() }.disabled(model.busy)
            }
            CloseButton(action: dismiss)
        }
        .noticeBar(tint: Palette.warning)
    }
}

// MARK: - Setup

private struct SetupView: View {
    @Bindable var model: Model

    var body: some View {
        VStack(spacing: 16) {
            if model.busy {
                ProgressView()
                Text(model.connection).foregroundStyle(.secondary)
            } else {
                Image(systemName: "iphone.and.arrow.forward").font(.system(size: 44)).foregroundStyle(.secondary)
                Text(L("setup.title", "Connect Your Android Phone")).font(.title2.weight(.semibold))
                Text(L("setup.body", "Sign in to Microsoft once and approve one QR code on your phone to connect messages, notifications, and file receiving together."))
                    .foregroundStyle(.secondary)
                Button(L("pairing.step.phoneLink", "Connect Phone")) { model.showDeviceNamePrompt(.initialRegistration) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                TextAction(title: L("setup.clearPrevious", "Clear Previous Connection"), tint: .secondary) { model.confirmUnlink = true }
                    .font(.callout)
                    .padding(.top, 12)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let error = model.error {
                ErrorBanner(model: model, message: error, offersReconnect: false) { model.error = nil }
            }
        }
    }

}

private struct DeviceNameSheet: View {
    @Bindable var model: Model
    let prompt: DeviceNamePrompt
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("deviceName.title", "Mac Display Name")).font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(L("deviceName.subtitle", "This name appears in the device list on your phone."))
                    .foregroundStyle(.secondary)
            }
            TextField(L("deviceName.title", "Mac Display Name"), text: $model.deviceNameDraft, prompt: Text(L("deviceName.placeholder", "Enter name")))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit(model.saveDeviceName)
            HStack {
                Button(L("deviceName.useDefault", "Use Default Name")) { model.deviceNameDraft = DeviceDisplayNamePreference.defaultName }
                    .disabled(model.deviceNameDraft == DeviceDisplayNamePreference.defaultName)
                Spacer()
                Button(L("common.cancel", "Cancel"), action: model.cancelDeviceNamePrompt)
                    .keyboardShortcut(.cancelAction)
                Button(prompt == .initialRegistration ? L("common.continue", "Continue") : L("common.save", "Save"), action: model.saveDeviceName)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canSaveDeviceName)
            }
        }
        .padding(28)
        .frame(width: 440)
        .onAppear { nameFocused = true }
    }
}

private struct PairingSheet: View {
    let model: Model
    @State private var copiedCode = false

    var body: some View {
        VStack(spacing: 16) {
            Text(model.pairingStep?.title ?? L("pairing.step.phoneLink", "Connect Phone"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            content
            Button(model.pairingCancelling
                   ? L("pairing.cancelling", "Canceling…")
                   : model.pairingStep == .fileReceiving ? L("pairing.later", "Set Up Later") : L("common.cancel", "Cancel")) {
                model.cancelPairing()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(model.pairingCancelling)
        }
        .multilineTextAlignment(.center)
        .padding(28)
        .frame(width: 440)
    }

    @ViewBuilder private var content: some View {
        switch model.pairing {
        case let .code(url, code):
            heading(L("pairing.signIn.title", "Sign in with your Microsoft account"), model.pairingStep == .fileReceiving
                ? L("pairing.signIn.bodyFileReceiving", "Sign in with the same account you used to set up Phone Link, then enter the code below.")
                : L("pairing.signIn.bodyDefault", "Use your browser to sign in, then enter the code below."))
            Text(code)
                .font(.system(.title, design: .monospaced))
                .textSelection(.enabled)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: shapeSmall, style: .continuous))
            HStack {
                Button(L("pairing.signIn.openBrowser", "Open Browser")) { NSWorkspace.shared.open(url) }
                    .buttonStyle(.borderedProminent)
                Button(copiedCode ? L("pairing.signIn.copied", "Copied") : L("pairing.signIn.copyCode", "Copy Code"), systemImage: copiedCode ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copiedCode = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedCode = false
                    }
                }
            }
        case let .qr(url):
            heading(L("pairing.qr.title", "Scan the QR code"), model.pairingStep == .fileReceiving
                ? L("pairing.qr.bodyFileReceiving", "Scan this QR code for file receiving in Link to Windows on the same Android phone.")
                : L("pairing.qr.bodyDefault", "Scan this QR code in Link to Windows on your Android phone."))
            if let qr = qrImage(url) {
                Image(nsImage: qr).interpolation(.none).resizable()
                    .frame(width: 220, height: 220).padding(12).background(Palette.qrPaper)
                    .clipShape(RoundedRectangle(cornerRadius: shapeSmall, style: .continuous))
                    .accessibilityLabel(L("pairing.qr.accessibility", "Phone pairing QR code"))
            }
        case .awaitingPermission:
            ProgressView()
            heading(L("pairing.approve.title", "Approve on your phone"), L("pairing.approve.body", "Allow the connection request shown on your phone to continue."))
        case .registering:
            ProgressView()
            heading(L("pairing.registering.title", "Registering your phone"), nil)
        case nil:
            ProgressView()
            Text(L("pairing.preparing", "Preparing connection")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func heading(_ title: String, _ detail: String?) -> some View {
        Text(title).font(.title2.weight(.semibold))
        if let detail { Text(detail).foregroundStyle(.secondary) }
    }

    private func qrImage(_ url: URL) -> NSImage? {
        let qr = CIFilter.qrCodeGenerator()
        qr.message = Data(url.absoluteString.utf8)
        guard let image = qr.outputImage, let pixels = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: pixels, size: image.extent.size)
    }
}

// MARK: - Device

private extension PhoneStatus.Network {
    var title: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .ethernet: L("phone.network.ethernet", "Ethernet")
        case .cellular: L("phone.network.cellular", "Cellular")
        }
    }
}

private struct DeviceView: View {
    @Bindable var model: Model
    @State private var confirmNameReRegistration = false

    var body: some View {
        Form {
            Section { PhoneHero(model: model) }
            Section(L("settings.section.notifications", "Notifications")) {
                // Each explanation is the control's own subtitle, not a row of its own.
                Toggle(isOn: $model.useAppBanner) {
                    Text(L("settings.banner.toggle", "Show Notifications as App Banners"))
                    Text(model.useAppBanner
                         ? L("settings.banner.subtitleOn", "Shows banners with your phone's app icon in the top-right corner. Notification Center history and Focus modes do not apply.")
                         : L("settings.banner.subtitleOff", "Uses macOS Notification Center. Notifications display the PhoneLinkMac icon on the left."))
                }
                if model.useAppBanner {
                    Picker(selection: $model.bannerSeconds) {
                        Text(L("settings.banner.duration7s", "7 seconds")).tag(7)
                        Text(L("settings.banner.duration15s", "15 seconds")).tag(15)
                        Text(L("settings.banner.duration30s", "30 seconds")).tag(30)
                        Text(L("settings.banner.durationUntilClosed", "Until Closed")).tag(0)
                    } label: {
                        Text(L("settings.banner.duration", "Banner Duration"))
                        Text(L("settings.banner.durationSubtitle", "Banners stay open while hovered. Missed notifications remain in Recent Notifications in the menu bar."))
                    }
                    LabeledContent(L("settings.banner.test", "Test Banner")) {
                        Button(L("settings.banner.preview", "Preview")) { model.previewBanner() }
                            .disabled(model.notifications.isEmpty)
                    }
                }
                LabeledContent(L("settings.macNotificationPermission", "Mac Notification Permission")) {
                    HStack(spacing: 8) {
                        Text(notificationStatusLabel).foregroundStyle(.secondary)
                        if model.notificationStatus != .authorized {
                            Button(model.notificationStatus == .denied
                                   ? L("settings.notificationPermission.openSettings", "Open Notification Settings")
                                   : L("settings.notificationPermission.allow", "Allow Notifications")) { model.requestNotificationPermission() }
                        }
                    }
                }
                .accessibilityElement(children: .contain)
            }
            Section(L("settings.section.messagesAndSharing", "Messages & Sharing")) {
                if model.contacts.denied {
                    LabeledContent {
                        Button(L("settings.openSystemSettings", "Open Settings")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    } label: {
                        Text(L("settings.contacts.toggle", "Show Contact Names"))
                        Text(L("settings.contacts.denied", "Contacts access is denied. Allow access in System Settings > Privacy & Security."))
                            .foregroundStyle(Palette.error)
                    }
                } else {
                    Toggle(isOn: Binding(get: { model.contacts.enabled }, set: { model.contacts.setEnabled($0) })) {
                        Text(L("settings.contacts.toggle", "Show Contact Names"))
                        Text(L("settings.contacts.subtitle", "Shows saved contact names instead of phone numbers."))
                            .foregroundStyle(Color.secondary)
                    }
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        if case .connecting = model.fileReceivingState {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        }
                        if model.canSetUpFileReceiving {
                            Button(L("common.setUp", "Set Up"), action: model.setUpFileReceiving)
                                .disabled(model.busy)
                        } else if case .failed = model.fileReceivingState {
                            Button(L("common.reconnect", "Reconnect"), action: model.retryFileReceiving)
                                .disabled(model.busy || model.status == nil)
                        } else {
                            Text(model.fileReceivingState.text).foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    Text(L("settings.fileReceiving.title", "Receive Files from Phone"))
                    Text(fileReceivingProblem ?? L("settings.fileReceiving.subtitle", "Saves files shared from your phone to your Downloads folder."))
                        .foregroundStyle(fileReceivingProblem == nil ? Color.secondary : Palette.error)
                }
                Toggle(isOn: $model.clipboardEnabled) {
                    Text(L("settings.clipboard.toggle", "Share Clipboard"))
                    Text(model.attemptNanoOnReconnect
                         ? L("settings.clipboard.subtitleBidirectional", "Share copied text and images between your Mac and phone.")
                         : L("settings.clipboard.subtitleOneWay", "Sends copied text and images to your phone. Receiving from your phone requires a direct connection."))
                }
            }
            Section(L("settings.section.thisMac", "This Mac")) {
                LabeledContent(L("deviceName.title", "Mac Display Name")) {
                    HStack(spacing: 8) {
                        Text(model.deviceName).foregroundStyle(.secondary).lineLimit(1)
                        Button(L("settings.deviceName.change", "Change Name")) { model.showDeviceNamePrompt(.changeName) }
                            .disabled(model.busy)
                    }
                }
                if model.canReRegisterDeviceName {
                    Button(L("settings.deviceName.reRegister", "Re-register with Saved Name")) { confirmNameReRegistration = true }
                        .disabled(model.busy)
                }
                Toggle(isOn: Binding(get: { model.loginItem }, set: { model.setLoginItem($0) })) {
                    Text(L("settings.launchAtLogin.toggle", "Launch at Login"))
                    Text(L("settings.launchAtLogin.subtitle", "Automatically reconnects using saved connection info after restarting your Mac."))
                }
            }
            Section(L("settings.section.connection", "Connection")) {
                Toggle(isOn: $model.attemptNanoOnReconnect) {
                    Text(L("settings.directLink.toggle", "Prefer Direct Connection"))
                    Text(L("settings.directLink.subtitle", "When off, connects only through Microsoft's relay server. File transfers and receiving clipboard items from your phone will be unavailable."))
                }
                Button(L("alert.unlink.action", "Unlink"), role: .destructive) { model.confirmUnlink = true }
                    .disabled(model.busy)
            }
            Section {
                DisclosureGroup(L("settings.diagnostics.title", "Diagnostics")) {
                    if model.diagnostics.isEmpty {
                        Text(L("settings.diagnostics.empty", "No logs yet.")).foregroundStyle(.secondary)
                    } else {
                        Text(model.diagnostics.joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert(L("settings.reRegister.alertTitle", "Re-register with saved name?"), isPresented: $confirmNameReRegistration) {
            Button(L("settings.reRegister.alertAction", "Unlink & Re-register"), role: .destructive) { model.unlink(reRegister: true) }
            Button(L("common.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("settings.reRegister.alertMessage", "This unlinks your existing messages, notifications, and file-receiving registration from your Microsoft account. You'll need to sign in to Microsoft and approve a QR code on your phone again."))
        }
    }

    private var fileReceivingProblem: String? {
        if case let .failed(reason) = model.fileReceivingState { return reason }
        return model.fileReceivingSetupNote
    }

    private var notificationStatusLabel: String {
        switch model.notificationStatus {
        case .authorized, .provisional, .ephemeral: L("settings.notificationStatus.authorized", "Allowed")
        case .denied: L("settings.notificationStatus.denied", "Denied")
        case .notDetermined: L("settings.notificationStatus.notDetermined", "Not Requested")
        @unknown default: L("settings.notificationStatus.unknown", "Check Needed")
        }
    }
}

// MARK: - Notifications

private struct NotificationsView: View {
    let model: Model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmAll = false

    private struct NotificationGroup: Identifiable {
        let key: String
        let packageName: String
        let displayName: String
        let items: [PhoneNotification]
        var id: String { key }
    }

    private var groups: [NotificationGroup] {
        let sorted = model.visibleNotifications.sorted { $0.posted > $1.posted }
        return Dictionary(grouping: sorted) { $0.packageName.isEmpty ? $0.app : $0.packageName }
            .map { key, items in
                let first = items.first
                let pkg = first?.packageName ?? ""
                let name = first.map { model.appDisplayName(for: $0) } ?? (key.isEmpty ? L("common.unknownApp", "Unknown App") : key)
                return NotificationGroup(key: key, packageName: pkg, displayName: name, items: items)
            }
            .sorted { ($0.items.first?.posted ?? .distantPast) > ($1.items.first?.posted ?? .distantPast) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(groups) { group in
                        VStack(spacing: 0) {
                            NotificationGroupHeader(
                                icon: AppIconView(packageName: group.packageName, image: model.appIcon(for: group.packageName), size: 20, name: group.displayName),
                                name: group.displayName,
                                count: group.items.count,
                                enabled: model.status != nil
                            ) { model.scheduleDismiss(group.items.map(\.id)) }
                            ForEach(Array(group.items.enumerated()), id: \.element.id) { _, item in
                                Divider().padding(.leading, 14)
                                NotificationRow(model: model, item: item, highlighted: model.highlightedNotificationID == item.id)
                                    .id(item.id)
                            }
                        }
                        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: shapeLarge, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                        .clipShape(RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
                    }
                }
                .padding(16)
            }
            .onAppear {
                model.markNotificationsViewed()
                focusHighlighted(proxy)
            }
            .onChange(of: model.highlightedNotificationID) { focusHighlighted(proxy) }
        }
        .onChange(of: model.notifications) { model.markNotificationsViewed() }
        .overlay {
            if model.visibleNotifications.isEmpty {
                ContentUnavailableView(L("notifications.empty.title", "No Notifications"), systemImage: "bell.slash",
                                       description: Text(L("notifications.empty.description", "New notifications from your phone will appear here.")))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.notificationRecovery.isDelayed {
                HStack {
                    Label(L("notifications.delayed", "Notification updates delayed"), systemImage: "clock.badge.exclamationmark")
                    Spacer()
                    if let last = model.notificationRecovery.lastSuccess {
                        Text(LF("notifications.lastUpdated", "Last updated %@", timeText(last)))
                            .foregroundStyle(.secondary)
                    }
                }
                .noticeBar()
            }
        }
        .toolbar {
            ToolbarItem {
                Button(L("notifications.clearAll", "Clear All"), systemImage: "trash") { confirmAll = true }
                    .labelStyle(.titleAndIcon)
                    .disabled(model.visibleNotifications.isEmpty || model.status == nil)
                    .help(L("notifications.clearAll.help", "Clear all notifications on your phone"))
            }
        }
        .confirmationDialog(
            LF("notifications.confirmClearAll.title", "Clear all %lld notifications?", Int64(model.visibleNotifications.count)),
            isPresented: $confirmAll,
            titleVisibility: .visible
        ) {
            Button(L("common.clear", "Clear"), role: .destructive) {
                model.scheduleDismiss(model.visibleNotifications.map(\.id))
            }
            Button(L("common.cancel", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("notifications.confirmClearAll.message", "They will also be cleared on your phone."))
        }
    }

    private func focusHighlighted(_ proxy: ScrollViewProxy) {
        guard let target = model.highlightedNotificationID else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            proxy.scrollTo(target, anchor: .center)
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            if model.highlightedNotificationID == target {
                withAnimation(.easeOut(duration: 0.25)) { model.highlightedNotificationID = nil }
            }
        }
    }
}

/// "방금 전", "5분 전", "2시간 전" for today's notifications; older ones keep their date and time.
private struct RelativeTime: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text(text(at: context.date))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func text(at now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        guard seconds >= 0, Calendar.current.isDateInToday(date) else { return notificationDate(date) }
        if seconds < 60 { return L("time.justNow", "Just now") }
        if seconds < 3600 { return LF("time.minutesAgo", "%lld mins ago", Int64(seconds / 60)) }
        if seconds < 6 * 3600 { return LF("time.hoursAgo", "%lld hrs ago", Int64(seconds / 3600)) }
        return notificationDate(date)
    }
}

private struct NotificationGroupHeader: View {
    let icon: AppIconView
    let name: String
    let count: Int
    let enabled: Bool
    let clear: () -> Void
    @State private var hovering = false
    @FocusState private var clearFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            icon
            Text(name).font(.subheadline.weight(.semibold))
            if count > 1 {
                Text("\(count)")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.fill.secondary, in: Capsule())
            }
            Spacer()
            // Clearing is destructive, so it is quiet grey text rather than an accent-colored action.
            TextAction(title: L("common.clear", "Clear"), tint: .secondary, action: clear)
                .font(.callout)
                .disabled(!enabled)
                .focused($clearFocused)
                .opacity(hovering || clearFocused ? 1 : 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 11)
        .padding(.bottom, 9)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
    }
}

/// Group chats arrive titled "그룹: name"; the prefix adds nothing once the row shows a group glyph.
private func notificationTitle(_ item: PhoneNotification) -> String {
    let prefix = "그룹: "
    return item.title.hasPrefix(prefix) ? String(item.title.dropFirst(prefix.count)) : item.title
}

/// The title already names the sender, so a repeated "sender:" prefix on each line is dropped.
private func notificationBody(_ item: PhoneNotification) -> String {
    strippingTitlePrefix(item.body, of: item)
}

/// Alert text (newest messages of a conversation); the full body stays on the notifications tab.
private func notificationPreview(_ item: PhoneNotification) -> String {
    strippingTitlePrefix(item.preview, of: item)
}

private func strippingTitlePrefix(_ text: String, of item: PhoneNotification) -> String {
    let title = notificationTitle(item)
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { (line: Substring) -> String in
        let text = String(line)
        for prefix in [title + ":", item.title + ":"] where text.hasPrefix(prefix) {
            return String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return text
    }
    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    .markingBarePhotoPlaceholders()
    .droppingImageCaptionRepeats()
    .joined(separator: "\n")
}

extension PhoneNotification.Action {
    /// Apps name the same "mark as read" action differently (읽음, 읽음으로 표시하기, Mark as read).
    /// Show one name everywhere; the phone still receives the action by its index.
    var isMarkReadAction: Bool {
        Self.isMarkReadLabel(name)
    }

    var stableCategoryKey: String {
        isMarkReadAction ? "mark_read" : "raw:\(name)"
    }

    var title: String {
        isMarkReadAction ? L("notification.action.markRead", "Mark as Read") : name
    }

    static func isMarkReadLabel(_ label: String) -> Bool {
        markReadNames.contains(label.trimmingCharacters(in: .whitespaces).lowercased())
    }

    private static let markReadNames: Set<String> = [
        "읽음", "읽음 표시", "읽음으로 표시", "읽음으로 표시하기", "읽음 처리", "mark as read", "mark read",
    ]
}

extension Array where Element == String {
    /// Captioned photos arrive as "🖼 caption", a photo without a caption as a bare "사진".
    /// When the same body already marks its photos, give the bare one the same mark.
    func markingBarePhotoPlaceholders() -> [String] {
        guard contains(where: { $0.hasPrefix("🖼") }) else { return self }
        return map { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            return text == "사진" || text == "Photo" ? "🖼 \(text)" : line
        }
    }

    /// Messaging-style notifications list a photo as "🖼 caption" and then repeat the whole
    /// caption, which can span several lines. Keep the marked copy and drop the repeat.
    func droppingImageCaptionRepeats() -> [String] {
        var result: [String] = []
        var segment: [String] = []
        func flush() {
            defer { segment = [] }
            guard let first = segment.first, first.hasPrefix("🖼"), segment.count.isMultiple(of: 2) else {
                result += segment; return
            }
            let plain = [first.dropFirst().trimmingCharacters(in: .whitespaces)] + segment.dropFirst()
            let half = segment.count / 2
            let same = zip(plain[..<half], plain[half...]).allSatisfy {
                $0.trimmingCharacters(in: .whitespaces) == $1.trimmingCharacters(in: .whitespaces)
            }
            result += same ? Array(segment[..<half]) : segment
        }
        for line in self {
            if line.hasPrefix("🖼") { flush() }
            segment.append(line)
        }
        flush()
        return result
    }
}

private struct NotificationRow: View {
    let model: Model
    let item: PhoneNotification
    var highlighted = false
    @State private var hovering = false
    @State private var expanded = false
    @State private var replying = false
    @State private var replyText = ""
    @FocusState private var focusedAction: Int?
    @FocusState private var replyFocused: Bool

    private var showsActions: Bool { hovering || focusedAction != nil }

    private static let groupPrefix = "그룹: "

    private var isGroup: Bool { item.title.hasPrefix(Self.groupPrefix) }
    private var title: String { notificationTitle(item) }

    private var bodyText: String { notificationBody(item) }

    private var isLong: Bool { bodyText.split(separator: "\n").count > 3 || bodyText.count > 160 }
    private var canAct: Bool { model.status != nil }

    var body: some View {
        let text = bodyText
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isGroup {
                    Image(systemName: "person.2.fill").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel(L("notifications.group.accessibility", "Group"))
                }
                Text(title).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 8)
                // One clock format for the whole list, the same one the message list uses.
                Text(notificationDate(item.posted))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1)
                // Actions sit at the trailing edge in fixed slots, so clear lands in the same
                // place on every row whether or not the app allows a reply.
                HStack(spacing: 8) {
                    IconButton(title: L("common.reply", "Reply"), systemImage: "arrowshape.turn.up.left") { beginReply() }
                        .focused($focusedAction, equals: -1)
                        .opacity(item.canReply ? 1 : 0)
                        .disabled(!item.canReply)
                        .accessibilityHidden(!item.canReply)
                    IconButton(title: L("common.clear", "Clear"), systemImage: "xmark") { model.scheduleDismiss([item.id]) }
                        .foregroundStyle(showsActions ? .primary : .secondary)
                        .focused($focusedAction, equals: -2)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .disabled(!canAct)
            }
            if !item.subtitle.isEmpty {
                Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
            }
            if !text.isEmpty {
                Text(linkified(text)).lineLimit(expanded ? nil : 3).textSelection(.enabled)
                if isLong {
                    TextAction(title: expanded ? L("notifications.showLess", "Show Less") : L("notifications.showMore", "Show More")) { expanded.toggle() }
                        .font(.callout)
                }
            }
            if !item.regularActions.isEmpty {
                // The app's own actions get a row of their own, so they are always visible and
                // never squeeze the title.
                HStack(spacing: 6) {
                    ForEach(item.regularActions, id: \.index) { action in
                        Button(action.title) { model.notificationAction(item.id, actionIndex: action.index) }
                            .focused($focusedAction, equals: Int(action.index))
                    }
                }
                .controlSize(.small)
                .disabled(!canAct)
                .padding(.top, 3)
            }
            if replying {
                // Reply in place, with the notification still readable above.
                HStack(spacing: 6) {
                    TextField(L("common.reply", "Reply"), text: $replyText)
                        .textFieldStyle(.roundedBorder)
                        .focused($replyFocused)
                        .onSubmit(sendReply)
                        .onExitCommand { replying = false }
                    Button(L("common.send", "Send"), action: sendReply)
                        .disabled(!canAct || replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(L("common.cancel", "Cancel")) { replying = false }
                }
                .controlSize(.small)
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            if highlighted { Rectangle().fill(Color.accentColor.opacity(0.14)) }
            else if hovering { Rectangle().fill(.fill.quaternary) }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .contextMenu {
            if canAct {
                if item.canReply { Button(L("common.reply", "Reply")) { beginReply() } }
                ForEach(item.regularActions, id: \.index) { action in
                    Button(action.title) { model.notificationAction(item.id, actionIndex: action.index) }
                }
                Button(L("common.clear", "Clear"), role: .destructive) { model.scheduleDismiss([item.id]) }
            }
        }
        .accessibilityActions {
            if canAct {
                if item.canReply { Button(L("common.reply", "Reply")) { beginReply() } }
                ForEach(item.regularActions, id: \.index) { action in
                    Button(action.title) { model.notificationAction(item.id, actionIndex: action.index) }
                }
                Button(L("common.clear", "Clear")) { model.scheduleDismiss([item.id]) }
            }
        }
    }

    private func beginReply() {
        replying = true
        replyFocused = true
    }

    private func sendReply() {
        let text = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canAct, !text.isEmpty else { return }
        model.notificationAction(item.id, reply: text)
        replyText = ""
        replying = false
    }
}

private struct AppIconView: View {
    let packageName: String
    let image: NSImage?
    let size: CGFloat
    var name = ""

    private var isLinkToWindows: Bool {
        packageName == "com.microsoft.appmanager" || packageName == "com.microsoft.appmanager.dev"
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            } else if isLinkToWindows {
                Image(systemName: "link.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(Color.accentColor)
            } else if let letter = name.first(where: { $0.isLetter || $0.isNumber }) {
                Text(String(letter).uppercased())
                    .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .background(.fill, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            } else {
                Image(systemName: "app.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Messages

private struct MessagesView: View {
    @Bindable var model: Model
    @State private var query = ""
    @AppStorage("contactsHintDismissed") private var contactsHintDismissed = false
    @Environment(\.controlActiveState) private var activeState

    private func syncFront() {
        model.messagesInFront = activeState == .key
        model.markVisibleConversationRead()
    }

    var body: some View {
        let rows = filtered
        HSplitView {
            conversationList(rows)
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 340, maxHeight: .infinity)
            detail
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .searchable(text: $query, placement: .toolbar, prompt: L("messages.search.prompt", "Search conversations"))
        .onAppear(perform: syncFront)
        .onChange(of: activeState) { syncFront() }
        .onDisappear { model.messagesInFront = false }
        .toolbar {
            ToolbarItemGroup {
                Toggle(isOn: $model.unreadOnly) {
                    Label(L("messages.toolbar.unreadOnly", "Unread Only"), systemImage: model.unreadOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .tint(model.unreadOnly ? Color.accentColor : nil)
                .help(model.unreadOnly ? L("messages.toolbar.showAllHelp", "Show all conversations (⌘U)") : L("messages.toolbar.unreadOnlyHelp", "Show unread conversations only (⌘U)"))
                Button { model.startCompose() } label: { Label(L("menu.newMessage", "New Message"), systemImage: "square.and.pencil") }
                    .labelStyle(.titleAndIcon)
                    .help(L("messages.toolbar.composeHelp", "Compose new message (⌘N)"))
                Menu {
                    Button(L("menu.markAllRead", "Mark All as Read"), systemImage: "envelope.open") { model.confirmMarkAllRead = true }
                        .disabled(model.status == nil || model.unreadTotal == 0)
                    Button(L("messages.toolbar.reloadAll", "Reload All Messages"), systemImage: "arrow.clockwise") { model.requestAllMessages() }
                        .disabled(model.status == nil || model.syncing)
                } label: {
                    Label(L("messages.toolbar.more", "More"), systemImage: "ellipsis.circle")
                }
                .help(L("messages.toolbar.moreHelp", "Mark all as read, reload all messages"))
            }
        }
    }

    /// Matches a conversation by its name, number, or any message in it.
    private var filtered: [PhoneConversation] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = model.conversations
        if model.unreadOnly { list = list.filter { $0.unreadCount > 0 } }
        guard !text.isEmpty else { return list }
        // Name and number are cheap; a thread's messages are read only when those miss, up to the first match.
        return list.filter { conv in
            title(of: conv, contacts: model.contacts).localizedStandardContains(text)
                || conv.addresses.contains { $0.localizedStandardContains(text) }
                || (model.messagesByThread[conv.id] ?? []).contains { messageDisplayBody($0).localizedStandardContains(text) }
        }
    }

    private func conversationList(_ rows: [PhoneConversation]) -> some View {
        List(rows, selection: Binding(get: { model.selectedConversationId }, set: { model.selectConversation($0) })) { conv in
            let rawBody = conv.latestMessage?.body ?? ""
            let displayBody = conv.latestMessage.map(messageDisplayBody) ?? ""
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(conv.unreadCount > 0 ? Color.accentColor : Color.clear)
                    .frame(width: 8, height: 8)
                    .padding(.top, 5)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title(of: conv, contacts: model.contacts))
                            .fontWeight(conv.unreadCount > 0 ? .semibold : .regular)
                            .lineLimit(1)
                        if isInternationalSender(rawBody) {
                            Text(L("messages.international.badge", "Int'l"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .overlay(Capsule().strokeBorder(.tertiary, lineWidth: 0.5))
                                .help(L("messages.international.help", "International SMS"))
                                .accessibilityLabel(L("messages.international.label", "International"))
                        }
                    }
                    Text(listPreview(displayBody))
                        .font(.callout)
                        .foregroundStyle(conv.unreadCount > 0 ? .primary : .secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                // Date pinned to the trailing edge; the unread count sits under it so it never
                // pushes the date out of line with its neighbours.
                VStack(alignment: .trailing, spacing: 5) {
                    if let date = conv.latestMessage?.date {
                        Text(listDate(date)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if conv.unreadCount > 1 {
                        Text("\(conv.unreadCount)")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.accentColor, in: Capsule())
                            .accessibilityHidden(true)
                    }
                }
                .fixedSize()
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityValue(conv.unreadCount > 0 ? LF("messages.unreadCount.accessibility", "%lld unread messages", Int64(conv.unreadCount)) : "")
            .tag(conv.id)
        }
        .listStyle(.inset)
        .safeAreaInset(edge: .top, spacing: 0) {
            // Contact names are off by default (macOS asks for access only when turned on), which
            // leaves the list as bare numbers; offer the switch where the numbers are.
            if !model.contacts.enabled, !model.contacts.denied, !contactsHintDismissed, !model.conversations.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(L("messages.contactsHint.text", "Show contact names instead of numbers"))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(L("messages.contactsHint.enable", "Turn On")) { model.contacts.setEnabled(true) }
                    CloseButton(title: L("messages.contactsHint.dismiss", "Dismiss this tip")) { contactsHintDismissed = true }
                }
                .noticeBar()
            }
        }
        .overlay {
            if rows.isEmpty, !model.conversations.isEmpty {
                if model.unreadOnly && query.isEmpty {
                    ContentUnavailableView(L("messages.empty.unreadTitle", "No Unread Conversations"), systemImage: "checkmark.circle",
                                           description: Text(L("messages.empty.unreadDescription", "You've read all your conversations.")))
                } else {
                    ContentUnavailableView.search(text: query)
                }
            } else if model.conversations.isEmpty {
                if model.syncing {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(model.syncResult ?? L("messages.empty.loading", "Fetching messages…")).foregroundStyle(.secondary)
                    }
                    .padding()
                } else {
                    ContentUnavailableView(L("messages.empty.title", "No Conversations"), systemImage: "message",
                                           description: Text(model.syncResult ?? L("messages.empty.description", "Messages from your phone will appear here.")))
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !model.conversations.isEmpty, let note = model.syncResult {
                HStack(spacing: 6) {
                    if model.syncing { ProgressView().controlSize(.small) }
                    Text(note).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(8)
                .background(.bar)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let id = model.selectedConversationId,
           let conv = model.conversations.first(where: { $0.id == id }) {
            ThreadView(model: model, conv: conv).id(conv.id)
        } else if model.composing {
            ComposeView(model: model)
        } else {
            ContentUnavailableView {
                Label(L("messages.empty.selectTitle", "Select a Conversation"), systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(L("messages.empty.selectDescription", "Choose a conversation from the list or compose a new message."))
            } actions: {
                Button(L("menu.newMessage", "New Message")) { model.startCompose() }
            }
        }
    }
}

private struct ThreadEntry: Identifiable {
    enum Kind { case message(PhoneMessage), pending(PendingSend) }
    let id: String
    let date: Date
    let kind: Kind
}

private struct ThreadImagePreview: Identifiable {
    let id: String
    let message: PhoneMessage
    let attachment: PhoneAttachment
    let image: NSImage
}

private struct ThreadView: View {
    @Bindable var model: Model
    let conv: PhoneConversation
    @FocusState private var composerFocused: Bool
    @State private var copiedAddress = false
    @State private var previewImage: ThreadImagePreview?

    private var entries: [ThreadEntry] {
        let sent = (model.messagesByThread[conv.id] ?? [])
            .map { ThreadEntry(id: "m\($0.id.value)-\($0.id.isMMS)-\($0.id.isRCS)", date: $0.date, kind: .message($0)) }
        let queued = model.pending
            .filter { $0.threadId == conv.id }
            .map { ThreadEntry(id: "p\($0.id)", date: $0.date, kind: .pending($0)) }
        return (sent + queued).sorted { $0.date < $1.date }
    }

    private var draft: Binding<String> {
        Binding(get: { model.drafts[conv.id] ?? "" }, set: { model.drafts[conv.id] = $0 })
    }

    /// A reply in a group thread has no verified way to reach every member from here.
    private var isGroup: Bool { conv.addresses.count > 1 }

    private var canSend: Bool {
        model.status != nil && !conv.addresses.isEmpty && !isGroup
            && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let items = entries
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title(of: conv, contacts: model.contacts)).font(.headline).lineLimit(1)
                        if (model.messagesByThread[conv.id] ?? []).contains(where: { isInternationalSender($0.body) }) {
                            Text(L("messages.international.label", "International")).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .overlay(Capsule().strokeBorder(.tertiary, lineWidth: 0.5))
                        }
                    }
                    if conv.addresses.contains(where: { model.contacts.name(for: $0) != nil }) {
                        Text(conv.addresses.map(formattedPhoneNumber).joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if !conv.addresses.isEmpty {
                    IconButton(title: copiedAddress ? L("messages.numberCopied", "Number Copied") : L("messages.copyNumber", "Copy Number"),
                               systemImage: copiedAddress ? "checkmark" : "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(conv.addresses.joined(separator: ", "), forType: .string)
                        copiedAddress = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.8))
                            copiedAddress = false
                        }
                    }
                    .foregroundStyle(copiedAddress ? Palette.success : .primary)
                }
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                            if index == 0 || !Calendar.current.isDate(items[index - 1].date, inSameDayAs: entry.date) {
                                Text(dayHeading(entry.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, index == 0 ? 0 : 10)
                                    .padding(.bottom, 2)
                            }
                            row(entry).id(entry.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: items.last?.id) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
                .overlay {
                    if items.isEmpty {
                        Text(L("messages.thread.empty", "No messages yet")).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            composer
        }
        .sheet(item: $previewImage) { item in
            VStack(spacing: 0) {
                ZStack {
                    Palette.imageBackdrop
                    Image(nsImage: item.image)
                        .resizable()
                        .scaledToFit()
                        .padding(20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                HStack(spacing: 12) {
                    Text(item.attachment.name ?? L("messages.attachment.photoFallback", "Photo attachment")).font(.headline).lineLimit(1)
                    Spacer()
                    Button(L("messages.attachment.saveToDownloads", "Save to Downloads"), systemImage: "arrow.down.circle") {
                        model.saveAttachment(for: item.message, attachment: item.attachment)
                    }
                    Button(L("common.close", "Close")) { previewImage = nil }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(14)
            }
            .frame(minWidth: 560, idealWidth: 720, minHeight: 440, idealHeight: 560)
        }
    }

    @ViewBuilder private func row(_ entry: ThreadEntry) -> some View {
        switch entry.kind {
        case let .message(message):
            MessageRow(model: model, message: message) { attachment, image in
                previewImage = ThreadImagePreview(
                    id: "\(attachment.id)-\(attachment.isRCS)",
                    message: message,
                    attachment: attachment,
                    image: image
                )
            }
        case let .pending(item): PendingRow(model: model, item: item, showsRecipient: false)
        }
    }

    @ViewBuilder private var composer: some View {
        if isGroup {
            Label(L("messages.groupReplyUnsupported", "Replying to group conversations isn't supported on this Mac yet. Reply from your phone."), systemImage: "person.2")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        } else {
            replyField
        }
    }

    private var replyField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(L("messages.composer.placeholder", "Text message"), text: draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: shapeLarge, style: .continuous).strokeBorder(.quaternary))
                    .focused($composerFocused)
                    .onSubmit(send)
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 26))
                        .frame(width: 28, height: 28)
                }
                .focusRingButton(.circle)
                .foregroundStyle(canSend ? sentBubble : Color.secondary)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .help(L("messages.composer.sendHelp", "Send (↩ or ⌘↩), New Line (⌥↩)"))
                .accessibilityLabel(L("common.send", "Send"))
            }
            if model.status == nil {
                Text(L("messages.composer.disconnectedHint", "You can send messages once connected to your phone.")).font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 12) {
                    Text(L("messages.composer.hintSend", "Return to send"))
                    Text(L("messages.composer.hintNewLine", "Option+Return for new line"))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            }
        }
        .padding(10)
        .onAppear { composerFocused = true }
    }

    private func send() {
        guard canSend else { return }
        composerFocused = true
        model.send(to: conv.addresses.first ?? "", body: draft.wrappedValue, threadId: conv.id)
        model.drafts[conv.id] = ""
    }
}

private struct Bubble: View {
    let text: String
    let outgoing: Bool
    var dimmed = false

    var body: some View {
        Text(linkified(text))
            .tint(outgoing ? Palette.onAccent : Palette.linkOnBubble)
            .textSelection(.enabled)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(bubbleFill(outgoing),
                        in: RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
            .foregroundStyle(outgoing ? Palette.onAccent : Color.primary)
            .opacity(dimmed ? 0.6 : 1)
    }
}

/// MMS attachments can't be opened on the Mac yet, so they show as a labeled placeholder.
private struct AttachmentSummary: View {
    let types: [String]
    let outgoing: Bool

    private var items: [(id: String, symbol: String, label: String)] {
        func count(_ prefix: String) -> Int { types.filter { $0.hasPrefix(prefix) }.count }
        let photos = count("image/"), videos = count("video/"), audio = count("audio/")
        let other = types.count - photos - videos - audio
        var out: [(String, String, String)] = []
        if photos > 0 { out.append(("photo", "photo", LF("messages.attachment.photos", "%lld photos", Int64(photos)))) }
        if videos > 0 { out.append(("video", "video", LF("messages.attachment.videos", "%lld videos", Int64(videos)))) }
        if audio > 0 { out.append(("audio", "waveform", LF("messages.attachment.audio", "%lld audio clips", Int64(audio)))) }
        if other > 0 { out.append(("other", "paperclip", LF("messages.attachment.other", "%lld attachments", Int64(other)))) }
        return out
    }

    var body: some View {
        ForEach(items, id: \.id) { item in
            Label(item.label, systemImage: item.symbol)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(bubbleFill(outgoing),
                            in: RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
                .foregroundStyle(outgoing ? Palette.onAccent : Color.primary)
                .help(L("messages.attachment.unsupportedHelp", "Attachments can't be viewed on this Mac yet. View them on your phone."))
        }
    }
}

private struct MessageRow: View {
    let model: Model
    let message: PhoneMessage
    var onPreviewImage: ((PhoneAttachment, NSImage) -> Void)? = nil

    private var displayBody: String { messageDisplayBody(message) }

    private var showsText: Bool {
        !(message.resolvedBodyPlaceholder == .multimediaMessage && (!message.attachments.isEmpty || !message.mediaAttachments.isEmpty))
    }

    private var accessibilityText: String {
        let time = timeText(message.date)
        let text = displayBody
        let attachmentCount = max(message.attachments.count, message.mediaAttachments.count)
        if attachmentCount > 0 {
            return message.isOutgoing
                ? LF("messages.accessibility.sentWithAttachments", "Sent message, %1$@: %2$@, %3$lld attachments", time, text, Int64(attachmentCount))
                : LF("messages.accessibility.receivedWithAttachments", "Received message, %1$@: %2$@, %3$lld attachments", time, text, Int64(attachmentCount))
        }
        return message.isOutgoing
            ? LF("messages.accessibility.sent", "Sent message, %1$@: %2$@", time, text)
            : LF("messages.accessibility.received", "Received message, %1$@: %2$@", time, text)
    }

    var body: some View {
        HStack(spacing: 0) {
            if message.isOutgoing { Spacer(minLength: 48) }
            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                if showsText { Bubble(text: displayBody, outgoing: message.isOutgoing) }
                if !message.mediaAttachments.isEmpty {
                    MediaAttachmentList(model: model, message: message, onPreviewImage: onPreviewImage)
                } else if !message.attachments.isEmpty {
                    AttachmentSummary(types: message.attachments, outgoing: message.isOutgoing)
                }
                HStack(spacing: 4) {
                    if message.isRCS { Text("RCS").font(.caption2).foregroundStyle(.secondary) }
                    Text(timeText(message.date)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 440, alignment: message.isOutgoing ? .trailing : .leading)
            if !message.isOutgoing { Spacer(minLength: 48) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }
}

private struct MediaAttachmentImage: View {
    let model: Model
    let message: PhoneMessage
    let attachment: PhoneAttachment
    let image: NSImage
    let onPreview: (() -> Void)?
    @State private var hovering = false
    @FocusState private var saveFocused: Bool

    var body: some View {
        Button {
            onPreview?()
        } label: {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 260, maxHeight: 260)
                .clipShape(RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
        }
        .focusRingButton(.rounded(shapeLarge))
        .accessibilityLabel(attachment.name ?? L("messages.attachment.photoFallback", "Photo attachment"))
        .accessibilityHint(L("messages.attachment.viewLargerHint", "Click to view larger"))
        .overlay(alignment: .bottomTrailing) {
            Button {
                model.saveAttachment(for: message, attachment: attachment)
            } label: {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 20))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Palette.overlayGlyph, Palette.overlayGlyphBase)
            }
            .focusRingButton(.circle, focus: $saveFocused)
            .padding(6)
            .opacity(hovering || saveFocused ? 1 : 0)
            .help(L("messages.attachment.saveToDownloads", "Save to Downloads"))
            .accessibilityLabel(L("messages.attachment.saveToDownloads", "Save to Downloads"))
        }
        .onHover { hovering = $0 }
        .contextMenu {
            if let onPreview {
                Button(L("messages.attachment.viewLarger", "View Larger"), action: onPreview)
            }
            Button(L("messages.attachment.saveToDownloads", "Save to Downloads")) {
                model.saveAttachment(for: message, attachment: attachment)
            }
        }
    }
}

private struct MediaAttachmentList: View {
    let model: Model
    let message: PhoneMessage
    var onPreviewImage: ((PhoneAttachment, NSImage) -> Void)? = nil

    var body: some View {
        ForEach(message.mediaAttachments) { attachment in
            if attachment.contentType.hasPrefix("image/"), let data = attachment.data,
               let image = DecodedImages.image("a\(attachment.id)-\(attachment.isRCS)-\(data.count)", data: data) {
                MediaAttachmentImage(
                    model: model,
                    message: message,
                    attachment: attachment,
                    image: image,
                    onPreview: onPreviewImage.map { handler in { handler(attachment, image) } }
                )
            } else {
                let busy = model.downloadingAttachmentIDs.contains(attachment.id)
                HStack(spacing: 8) {
                    Label(attachment.name ?? attachment.contentType, systemImage: attachment.contentType.hasPrefix("image/") ? "photo" : "paperclip")
                        .lineLimit(1)
                    if busy {
                        ProgressView().controlSize(.small)
                    } else if attachment.data != nil {
                        Button(L("common.save", "Save")) { model.saveAttachment(for: message, attachment: attachment) }
                            .buttonStyle(.borderless)
                    } else {
                        Button(L("messages.attachment.fetch", "Load")) { model.fetchAttachment(for: message, attachment: attachment) }
                            .buttonStyle(.borderless)
                            .disabled(model.status == nil)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(bubbleFill(message.isOutgoing),
                            in: RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
                .foregroundStyle(message.isOutgoing ? Palette.onAccent : Color.primary)
            }
        }
    }
}

private struct PendingRow: View {
    let model: Model
    let item: PendingSend
    let showsRecipient: Bool

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 3) {
                if showsRecipient {
                    Text(LF("messages.pending.to", "To: %@", item.to)).font(.caption).foregroundStyle(.secondary)
                }
                Bubble(text: item.body, outgoing: true, dimmed: item.state != .sent)
                switch item.state {
                case .awaitingConfirmation:
                    Text(L("messages.pending.awaitingConfirmation", "Waiting for phone confirmation")).font(.caption2).foregroundStyle(.secondary)
                case .unconfirmed:
                    Text(L("messages.pending.unconfirmed", "Delivery not confirmed")).font(.caption2).foregroundStyle(.secondary)
                case .sending:
                    Text(L("messages.pending.sending", "Sending")).font(.caption2).foregroundStyle(.secondary)
                case .sent:
                    Text(L("messages.pending.sent", "Delivered to phone")).font(.caption2).foregroundStyle(.secondary)
                case let .failed(reason):
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(LF("messages.pending.failed", "Failed to send. %@", reason)).font(.caption2).foregroundStyle(Palette.error)
                        HStack(spacing: 10) {
                            Button(L("messages.pending.resend", "Resend")) { model.retry(item.id) }
                            Button(L("common.delete", "Delete")) { model.discard(item.id) }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
            }
            .frame(maxWidth: 440, alignment: .trailing)
        }
    }
}

private struct ComposeView: View {
    @Bindable var model: Model
    @FocusState private var field: Field?
    private enum Field { case to, body }

    private var recent: [PendingSend] { model.pending.filter { $0.threadId == nil } }

    private var recipientTrimmed: String {
        model.smsTo.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var recipientDigits: String {
        recipientTrimmed.filter(\.isNumber)
    }

    private var hasValidRecipient: Bool {
        recipientDigits.count >= 3
            && recipientTrimmed.allSatisfy { $0.isASCII && ($0.isNumber || "+- ()".contains($0)) }
    }

    private var contactMatches: [ContactBook.Entry] {
        guard model.contacts.enabled, !recipientTrimmed.isEmpty else { return [] }
        let matches = model.contacts.search(recipientTrimmed)
        if matches.count == 1, matches[0].digits == recipientDigits { return [] }
        return matches
    }

    private var canSend: Bool {
        model.status != nil
            && hasValidRecipient
            && !model.smsBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section(L("menu.newMessage", "New Message")) {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(L("messages.compose.recipientLabel", "To"), text: $model.smsTo,
                              prompt: Text(model.contacts.enabled ? L("messages.compose.recipientPromptWithContacts", "Name or phone number") : L("messages.compose.recipientPromptNumberOnly", "Phone number")))
                        .focused($field, equals: .to)
                    if !contactMatches.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(contactMatches) { entry in
                                Button {
                                    model.smsTo = formattedPhoneNumber(entry.number)
                                    field = .body
                                } label: {
                                    HStack {
                                        Text(entry.name).fontWeight(.medium)
                                        Spacer()
                                        Text(formattedPhoneNumber(entry.number))
                                            .font(.callout)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .contentShape(Rectangle())
                                }
                                .focusRingButton()
                                if entry.id != contactMatches.last?.id { Divider() }
                            }
                        }
                        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: shapeTile, style: .continuous))
                    } else if !recipientTrimmed.isEmpty && !hasValidRecipient {
                        Text(L("messages.compose.invalidRecipient", "Enter a valid phone number or select a contact."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                TextField(L("messages.compose.bodyLabel", "Message"), text: $model.smsBody, axis: .vertical)
                    .lineLimit(3...8)
                    .focused($field, equals: .body)
                    .onSubmit {
                        if canSend { model.sendNewMessage() }
                    }
            }
            Section {
                HStack {
                    if model.status == nil {
                        Text(L("messages.composer.disconnectedHint", "You can send messages once connected to your phone.")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 12) {
                            Text(L("messages.compose.hintSend", "Return or ⌘↩ to send"))
                            Text(L("messages.compose.hintNewLine", "⌥↩ for new line"))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("common.cancel", "Cancel")) { model.composing = false }
                        .keyboardShortcut(.cancelAction)
                    Button(L("common.send", "Send")) { model.sendNewMessage() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help(L("messages.compose.sendHelp", "Send (↩ or ⌘↩)"))
                        .disabled(!canSend)
                }
            }
            if !recent.isEmpty {
                Section(L("messages.compose.sentSection", "Sent Messages")) {
                    ForEach(recent) { PendingRow(model: model, item: $0, showsRecipient: true) }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { field = model.smsTo.isEmpty ? .to : .body }
    }
}

private struct PhoneFilesView: View {
    let model: Model
    let photos: Bool
    /// Absolute folder path; empty means the browser's home (see `home`).
    @State private var folder: [String] = []
    @State private var preview: String?
    /// Set when the person stops the list load, so an empty list does not claim there are no files.
    @State private var stopped = false
    @State private var selection: Set<FileEntry.ID> = []
    @State private var selectingPhotos = false
    @State private var selectedPhotoIDs: Set<String> = []
    @State private var query = ""
    @State private var sortOrder = [KeyPathComparator(\FileEntry.name, comparator: .localizedStandard)]
    @FocusState private var searchFocused: Bool

    /// The deepest folder every loaded entry sits under. The phone lists everything below
    /// `storage/emulated/0`, so opening there skips a chain of folders that each hold one folder.
    private var home: [String] {
        var path: [String] = []
        descend: for _ in 0..<8 {
            // Stop at the internal storage root: below it, a half-loaded list could otherwise
            // drop the person inside whichever folder happened to arrive first.
            if path == ["storage", "emulated", "0"] { break }
            var only: String?
            for entry in model.files {
                if !entry.isDirectory, entry.folderComponents == path { break descend }  // a file lives here
                var full = entry.folderComponents
                if entry.isDirectory { full.append(entry.name) }
                guard full.count > path.count, full.starts(with: path) else { continue }
                let name = full[path.count]
                if let only, only != name { break descend }  // more than one folder here
                only = name
            }
            guard let only else { break }
            path.append(only)
        }
        return path
    }

    private var current: [String] { folder.isEmpty ? home : folder }

    /// Breadcrumb segments from home to the open folder; home gets a readable name.
    private var crumbs: [(title: String, path: [String])] {
        let base = home
        var result = [(title: storageTitle(base), path: [String]())]
        let open = current
        guard open.count > base.count, open.starts(with: base) else { return result }
        for depth in (base.count + 1)...open.count {
            result.append((title: open[depth - 1], path: Array(open.prefix(depth))))
        }
        return result
    }

    private func storageTitle(_ path: [String]) -> String {
        let internalStorage = ["storage", "emulated", "0"]
        if path.starts(with: internalStorage) {
            let rest = path.dropFirst(internalStorage.count)
            return ([L("files.storage.internal", "Internal Storage")] + rest).joined(separator: " › ")
        }
        if path.count >= 2, path[0] == "storage", path[1] != "emulated" {
            return ([L("files.storage.external", "External Storage")] + path.dropFirst(2)).joined(separator: " › ")
        }
        // Before the list arrives the browser will open at internal storage, so name it that from the start.
        return path.isEmpty ? L("files.storage.internal", "Internal Storage") : path.joined(separator: " › ")
    }

    private func goUp() {
        let open = current
        folder = open.count > home.count + 1 ? Array(open.dropLast()) : []
    }

    private func reload() {
        stopped = false
        if photos { model.refreshPhotos() }
        else { model.loadFiles(reset: true, all: true) }
    }

    /// The photo grid's fallback when the phone's media index has not arrived: camera files, newest first.
    private var rows: [PhoneFile] {
        Array(model.files.lazy.filter(\.isCameraPhoto).sorted {
            ($0.modifiedAt ?? .distantPast, $0.id) > ($1.modifiedAt ?? .distantPast, $1.id)
        }.prefix(200))
    }

    /// What the file table shows: the open folder, or every loaded match while searching.
    /// Folders stay on top whichever column sorts.
    private var entries: [FileEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let list = trimmed.isEmpty ? folderEntries : searchEntries(trimmed)
        return list.filter(\.isFolder).sorted(using: sortOrder)
            + list.filter { !$0.isFolder }.sorted(using: sortOrder)
    }

    /// One pass over the list: files in the open folder, and each subfolder with how many items
    /// it holds and when anything in it last changed.
    private var folderEntries: [FileEntry] {
        let open = current
        var files: [FileEntry] = []
        var children: [String: Set<String>] = [:]
        var latest: [String: Date] = [:]
        var own: [String: Date] = [:]
        for entry in model.files {
            let full = entry.folderComponents + [entry.name]
            guard full.count > open.count, full.starts(with: open) else { continue }
            let name = full[open.count]
            if full.count == open.count + 1 {
                if entry.isDirectory {
                    if children[name] == nil { children[name] = [] }
                    if let date = entry.modifiedAt { own[name] = date }
                } else {
                    files.append(FileEntry(id: entry.id, name: entry.name, file: entry, path: open,
                                           modified: entry.modifiedAt, size: entry.size, items: 0))
                }
                continue
            }
            children[name, default: []].insert(full[open.count + 1])
            if let date = entry.modifiedAt, date > latest[name] ?? .distantPast { latest[name] = date }
        }
        let folders = children.map { name, items in
            FileEntry(id: "folder:" + (open + [name]).joined(separator: "/"), name: name, file: nil,
                      path: open + [name], modified: own[name] ?? latest[name], size: 0, items: items.count)
        }
        return folders + files
    }

    /// Matches anywhere below home, folders included, capped so a one-letter search stays quick.
    private func searchEntries(_ text: String) -> [FileEntry] {
        let base = home
        var result: [FileEntry] = []
        var seen = Set<[String]>()
        for entry in model.files where result.count < 500 {
            let full = entry.folderComponents + [entry.name]
            guard full.count > base.count, full.starts(with: base) else { continue }
            let folderDepth = entry.isDirectory ? full.count : full.count - 1
            for index in base.count..<folderDepth where full[index].localizedStandardContains(text) {
                let path = Array(full[...index])
                if seen.insert(path).inserted {
                    result.append(FileEntry(id: "folder:" + path.joined(separator: "/"), name: full[index],
                                            file: nil, path: path, modified: nil, size: 0, items: -1))
                }
            }
            if !entry.isDirectory, entry.name.localizedStandardContains(text) {
                result.append(FileEntry(id: entry.id, name: entry.name, file: entry,
                                        path: entry.folderComponents, modified: entry.modifiedAt,
                                        size: entry.size, items: 0))
            }
        }
        return result
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Where a search result sits, from home down, so two files with one name can be told apart.
    private func location(of entry: FileEntry) -> String {
        let folderPath = entry.isFolder ? Array(entry.path.dropLast()) : entry.path
        let base = home
        guard folderPath.count > base.count, folderPath.starts(with: base) else { return storageTitle(base) }
        return folderPath.dropFirst(base.count).joined(separator: " › ")
    }

    private func open(_ id: FileEntry.ID?, in entries: [FileEntry]) {
        guard let id, let entry = entries.first(where: { $0.id == id }) else { return }
        if entry.isFolder {
            query = ""
            selection = []
            folder = entry.path
        } else {
            preview = entry.id
        }
    }

    private func selectedFiles(in entries: [FileEntry]) -> [PhoneFile] {
        guard !selection.isEmpty else { return [] }
        return entries.compactMap { selection.contains($0.id) ? $0.file : nil }
    }

    private func togglePhotoSelection(_ id: String) {
        if selectedPhotoIDs.contains(id) { selectedPhotoIDs.remove(id) }
        else { selectedPhotoIDs.insert(id) }
    }

    private func downloadSelectedPhotos() {
        if !model.mediaPhotos.isEmpty {
            let chosen = model.mediaPhotos.filter { selectedPhotoIDs.contains("\($0.id)") }
            guard !chosen.isEmpty else { return }
            model.downloadPhotos(chosen)
        } else {
            let chosen = rows.filter { selectedPhotoIDs.contains($0.id) }
            guard !chosen.isEmpty else { return }
            model.download(chosen)
        }
        selectedPhotoIDs = []
        selectingPhotos = false
    }

    var body: some View {
        let entries = photos ? [] : self.entries
        VStack(spacing: 0) {
            if !photos {
                pathBar
                if model.fileReceivingNeedsAttention { fileReceivingStatus }
            }
            if photos, model.link == .relay, model.mediaPhotos.isEmpty {
                HStack(spacing: 8) {
                    Text(model.nanoFailure ?? L("photos.relayHint", "You can browse photos and previews. Downloading originals requires a direct connection."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !model.attemptNanoOnReconnect {
                        Button(L("connection.direct.enable", "Enable Direct Connection")) { model.attemptNanoOnReconnect = true }
                    } else {
                        Button(model.nanoConnecting ? L("connection.direct.connecting", "Connecting Directly…") : L("connection.direct.retry", "Retry Direct Connection"), action: model.retryNano)
                            .disabled(model.nanoConnecting)
                    }
                }
                .noticeBar()
            }
            // Show at most one transient status strip above the content, prioritized by severity.
            if let issue = model.fileListIssue, issue.partial, !(photos && !model.mediaPhotos.isEmpty) {
                HStack(spacing: 8) {
                    WarningIcon()
                    Text(issue.title)
                    Text(issue.detail).foregroundStyle(.secondary).lineLimit(1)
                        .help(issue.detail)
                    Spacer(minLength: 8)
                    Button(L("files.loadMore.resume", "Continue Loading")) {
                        stopped = false
                        model.loadFiles(all: true)
                    }
                }
                .noticeBar(tint: Palette.warning)
            } else if let notice = model.fileNotice {
                HStack(spacing: 8) {
                    if notice.kind == .error {
                        WarningIcon()
                    } else if notice.kind == .success {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.success)
                            .accessibilityHidden(true)
                    }
                    Text(notice.text)
                        .foregroundStyle(notice.kind == .info ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CloseButton { model.fileNotice = nil }
                }
                .noticeBar(tint: notice.kind == .error ? Palette.warning : nil)
            }
            if photos {
                if !model.mediaPhotos.isEmpty { mediaGallery }
                else { gallery }
            }
            else {
                browser(entries)
                statusBar(count: entries.count)
            }
            // Pages load on their own; this only appears when loading stopped early
            // (the 32-page cap or the person pressed Stop). The file table has it in its status bar.
            if photos, canLoadMore, model.mediaPhotos.isEmpty {
                Button(photos ? L("photos.loadMore", "Load More Photos") : L("files.loadMore", "Load More Files")) {
                    stopped = false
                    model.loadFiles(all: true)
                }
                .padding(10)
            }
        }
        .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            PhotoPreviewSheet(model: model, items: previewItems(entries), photos: photos, selection: $preview)
                .frame(minWidth: 640, idealWidth: 780, minHeight: 480, idealHeight: 620)
        }
        .toolbar {
            if !photos {
                ToolbarItem(placement: .navigation) {
                    Button(searching ? L("files.toolbar.closeSearch", "Close Search") : L("files.toolbar.parentFolder", "Parent Folder"), systemImage: "chevron.left") {
                        if searching { query = "" } else { goUp() }
                    }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .help(searching ? L("files.toolbar.closeSearch", "Close Search") : L("files.toolbar.parentFolderHelp", "Parent Folder (⌘↑)"))
                    .disabled(!searching && current.count <= home.count)
                }
            }
            ToolbarItemGroup {
                // The file list shows its own progress in the status bar; photos have no status bar.
                if model.fileTransferBusy || (photos && model.filesBusy) { ProgressView().controlSize(.small) }
                if model.downloadTask != nil {
                    Button(L("files.toolbar.cancelDownload", "Cancel Download"), action: model.cancelDownload)
                }
                if photos {
                    let hasPhotos = !model.mediaPhotos.isEmpty || !rows.isEmpty
                    let canDownloadBatch = !selectedPhotoIDs.isEmpty
                        && (model.mediaPhotos.isEmpty ? model.canTransferFiles : (model.status != nil && !model.fileTransferBusy))
                    if selectingPhotos {
                        Button(LF("photos.toolbar.downloadCount", "Download %lld Photos", Int64(selectedPhotoIDs.count)), systemImage: "arrow.down.circle", action: downloadSelectedPhotos)
                            .labelStyle(.titleAndIcon)
                            .disabled(!canDownloadBatch)
                        Button(L("common.done", "Done")) {
                            selectingPhotos = false
                            selectedPhotoIDs = []
                        }
                    } else if hasPhotos {
                        Button(L("photos.toolbar.select", "Select"), systemImage: "checkmark.circle") {
                            selectingPhotos = true
                            selectedPhotoIDs = []
                        }
                        .labelStyle(.titleAndIcon)
                        .help(L("photos.toolbar.selectHelp", "Select multiple photos to download together"))
                    }
                } else {
                    let chosen = selectedFiles(in: entries)
                    Button(chosen.count > 1 ? LF("files.toolbar.downloadCount", "Download (%lld)", Int64(chosen.count)) : L("files.toolbar.download", "Download"), systemImage: "arrow.down.circle") {
                        model.download(chosen)
                    }
                    .labelStyle(.titleAndIcon)
                    .disabled(chosen.isEmpty || !model.canTransferFiles)
                    .help(chosen.isEmpty ? L("files.toolbar.downloadEmptyHelp", "Select files to download")
                          : model.canTransferFiles
                              ? (chosen.count == 1 ? LF("files.toolbar.downloadOneHelp", "Download %@", chosen[0].name) : LF("files.toolbar.downloadSelectedHelp", "Download %lld selected files", Int64(chosen.count)))
                              : L("files.toolbar.downloadDirectHelp", "A direct connection to your phone is required to download files"))
                    Button(L("files.toolbar.sendFiles", "Send Files"), systemImage: "square.and.arrow.up", action: chooseFiles)
                        .labelStyle(.titleAndIcon)
                        .disabled(!model.canTransferFiles)
                        .help(model.canTransferFiles ? L("files.toolbar.sendFilesHelp", "Send files from your Mac to your phone")
                              : model.fileTransferBusy ? L("files.toolbar.sendFilesBusyHelp", "You can send files after the current transfer finishes")
                              : L("files.toolbar.sendFilesDirectHelp", "A direct connection to your phone is required to send files"))
                }
                Button(L("files.toolbar.refresh", "Refresh"), systemImage: "arrow.clockwise", action: reload)
                .keyboardShortcut("r")
                .help(L("files.toolbar.refreshHelp", "Refresh (⌘R)"))
                .disabled(photos ? (model.status == nil && model.fileCatalog == nil) : (model.filesBusy || model.fileCatalog == nil))
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            !photos && model.canTransferFiles && model.shareFiles(urls)
        }
        .task(id: model.fileCatalog.map(ObjectIdentifier.init)) {
            if photos {
                if model.mediaPhotos.isEmpty, model.files.isEmpty { model.loadFiles(all: true) }
            } else if model.files.isEmpty {
                model.loadFiles(all: true)
            }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = L("common.send", "Send")
        panel.begin { result in
            if result == .OK { _ = model.shareFiles(panel.urls) }
        }
    }

    /// Only when receiving needs a hand: not set up yet, or failed. The steady state is in Settings.
    private var fileReceivingStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if case .failed = model.fileReceivingState {
                    WarningIcon()
                    Text(L("files.receivingBanner.failed", "Can't receive files from your phone right now"))
                } else {
                    Image(systemName: "arrow.down.to.line").accessibilityHidden(true)
                    Text(L("files.receivingBanner.needsSetup", "Setup is needed to receive files from your phone"))
                }
                if case .connecting = model.fileReceivingState {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Spacer(minLength: 8)
                if model.canSetUpFileReceiving {
                    Button(L("common.setUp", "Set Up"), action: model.setUpFileReceiving)
                        .disabled(model.busy)
                } else if case .failed = model.fileReceivingState {
                    Button(L("common.reconnect", "Reconnect"), action: model.retryFileReceiving)
                        .disabled(model.busy || model.status == nil)
                }
            }
            if let fileReceivingDetail {
                Text(fileReceivingDetail).font(.caption)
            }
        }
        .foregroundStyle(.secondary)
        .help(L("settings.fileReceiving.subtitle", "Saves files shared from your phone to your Downloads folder."))
        .noticeBar()
    }

    private var fileReceivingDetail: String? {
        if case let .failed(reason) = model.fileReceivingState { return reason }
        return model.fileReceivingSetupNote
    }

    /// Where the table is: the phone's storage, then each folder down to the open one.
    /// Ancestors are quiet buttons; the open folder is the one name in full weight.
    private var pathBar: some View {
        HStack(spacing: 4) {
            if searching {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(L("files.search.allFolders", "Searching all folders")).fontWeight(.semibold)
                if model.filesHaveMore || model.filesBusy {
                    Text(L("files.search.loadedOnly", "Only loaded files are searched")).font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
            } else {
                let trail = crumbs
                ForEach(Array(trail.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    let label = HStack(spacing: 5) {
                        if index == 0 {
                            Image(systemName: "iphone").foregroundStyle(.secondary)
                        } else {
                            Image(nsImage: FileIcons.folder).resizable().frame(width: 16, height: 16)
                        }
                        Text(crumb.title).lineLimit(1)
                    }
                    .frame(minHeight: minimumHit)
                    .contentShape(Rectangle())
                    if index == trail.count - 1 {
                        label.fontWeight(.semibold)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        Button { folder = crumb.path; selection = [] } label: { label }
                            .focusRingButton()
                            .foregroundStyle(.secondary)
                            .help(LF("files.breadcrumb.openHelp", "Open %@", crumb.title))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
    }

    private func browser(_ entries: [FileEntry]) -> some View {
        Table(entries, selection: $selection, sortOrder: $sortOrder) {
            TableColumn(L("files.column.name", "Name"), value: \.name, comparator: .localizedStandard) { entry in
                HStack(spacing: 7) {
                    Group {
                        if let file = entry.file {
                            PhoneFilePreview(file: file, catalog: model.fileCatalog)
                        } else {
                            Image(nsImage: FileIcons.folder).resizable().scaledToFit()
                        }
                    }
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    if searching {
                        Text(location(of: entry)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                            .layoutPriority(-1)
                    }
                }
                .help(searching ? "\(entry.name) — \(location(of: entry))" : entry.name)
            }
            .width(min: 200)
            TableColumn(L("files.column.modified", "Date Modified"), value: \.modifiedSort) { entry in
                Text(entry.modified.map(fileDate) ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 110, ideal: 150, max: 220)
            TableColumn(L("files.column.size", "Size"), value: \.sizeSort) { entry in
                Group {
                    if entry.isFolder {
                        Text(entry.items >= 0 ? LF("files.folder.itemCount", "%lld items", Int64(entry.items)) : "—")
                    } else {
                        Text(entry.size.formatted(.byteCount(style: .file)))
                    }
                }
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            .width(min: 64, ideal: 84, max: 130)
            .alignment(.trailing)
        }
        // Stripes behind an empty state read as rows that failed to load.
        .alternatingRowBackgrounds(entries.isEmpty ? .disabled : .enabled)
        .contextMenu(forSelectionType: FileEntry.ID.self) { ids in
            let files = entries.compactMap { ids.contains($0.id) ? $0.file : nil }
            if files.count > 1 {
                Button(LF("files.context.downloadCount", "Download %lld Files", Int64(files.count))) { model.download(files) }
                    .disabled(!model.canTransferFiles)
            } else if let id = ids.first, let entry = entries.first(where: { $0.id == id }) {
                if let file = entry.file {
                    Button(L("files.context.preview", "Preview")) { preview = entry.id }
                    Button(L("files.toolbar.download", "Download")) { model.download(file) }
                        .disabled(!model.canTransferFiles)
                    if searching {
                        Divider()
                        Button(L("files.context.openContainingFolder", "Open Containing Folder")) {
                            query = ""
                            folder = entry.path
                            selection = [entry.id]
                        }
                    }
                } else {
                    Button(L("common.open", "Open")) { open(entry.id, in: entries) }
                }
            }
        } primaryAction: { ids in
            open(ids.first, in: entries)
        }
        // Space previews the selected file, as Quick Look does in Finder.
        .onKeyPress(.space) {
            if preview != nil { preview = nil; return .handled }
            guard let file = selectedFiles(in: entries).first else { return .ignored }
            preview = file.id
            return .handled
        }
        .id(searching ? "search" : current.joined(separator: "/"))
        .searchable(text: $query, placement: .toolbar, prompt: L("files.search.prompt", "File name"))
        .searchFocused($searchFocused)
        .background {
            Button(L("files.search.button", "Search")) { searchFocused = true }
                .keyboardShortcut("f")
                .hidden()
        }
        .onChange(of: query) { selection = [] }
        .overlay {
            if entries.isEmpty {
                if searching {
                    ContentUnavailableView {
                        Label(LF("files.search.noMatch", "No files matching “%@”", query), systemImage: "magnifyingglass")
                    } description: {
                        Text(model.filesHaveMore || model.filesBusy
                             ? L("files.search.noMatchPartial", "Files that haven't loaded yet won't appear in search.")
                             : L("files.search.noMatchHint", "You can search by part of a file name."))
                    }
                } else if model.fileCatalog == nil, model.files.isEmpty {
                    // Before the phone answers there is no list yet, so "no files" would be a guess.
                    if [.checkingSavedEnrollment, .waitingForNetwork, .connecting, .reconnecting].contains(model.link) {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text(L("files.empty.connectingTitle", "Connecting to your phone"))
                            Text(L("files.empty.connectingBody", "Files will load once connected.")).font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        ContentUnavailableView(L("files.empty.disconnectedTitle", "Not Connected to Phone"), systemImage: "iphone.slash",
                                               description: Text(L("files.empty.disconnectedBody", "Your phone's files will appear here once connected.")))
                    }
                } else if model.filesBusy {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(L("files.empty.loadingTitle", "Loading phone files"))
                        Text(L("files.empty.loadingBody", "This may take a moment if your phone has many files."))
                            .font(.callout).foregroundStyle(.secondary)
                        Button(L("common.stop", "Stop")) { stopped = true; model.cancelFileLoad() }
                            .padding(.top, 4)
                    }
                } else if stopped || (model.fileListIssue != nil && model.files.isEmpty) {
                    ContentUnavailableView {
                        Label(stopped ? L("files.empty.stoppedTitle", "Stopped loading file list") : L("files.issue.failedTitle", "Could not load phone file list"),
                              systemImage: "folder.badge.questionmark")
                    } description: {
                        if !stopped, let issue = model.fileListIssue { Text(issue.detail) }
                    } actions: {
                        Button(L("files.empty.reload", "Reload"), action: reload)
                    }
                } else {
                    ContentUnavailableView {
                        Label(folder.isEmpty ? L("files.empty.noFilesTitle", "No Files") : L("files.empty.folderEmptyTitle", "This Folder Is Empty"), systemImage: "folder")
                    } description: {
                        Text(folder.isEmpty
                             ? L("files.empty.noFilesBody", "There are no files to show in your phone's internal storage. Drop files into this window to send them to your phone.")
                             : L("files.empty.folderEmptyBody", "Choose another folder or drop files here to send them to your phone."))
                    } actions: {
                        Button(L("files.toolbar.sendFiles", "Send Files"), systemImage: "square.and.arrow.up", action: chooseFiles)
                            .disabled(!model.canTransferFiles)
                    }
                }
            }
        }
    }

    private var canLoadMore: Bool {
        model.filesHaveMore && !model.filesBusy && model.fileCatalog != nil && !model.files.isEmpty
            && model.fileListIssue == nil
    }

    /// Finder's status bar: item count, loading progress, and direct-link hint laid out without overlap.
    private func statusBar(count: Int) -> some View {
        HStack(spacing: 10) {
            if model.filesBusy, !model.files.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).accessibilityHidden(true)
                    Text(LF("files.status.loadingCount", "Loading %lld files", Int64(model.files.count))).lineLimit(1)
                    TextAction(title: L("common.stop", "Stop")) { stopped = true; model.cancelFileLoad() }
                }
                .layoutPriority(1)
            } else if canLoadMore {
                TextAction(title: L("files.loadMore", "Load More Files")) {
                    stopped = false
                    model.loadFiles(all: true)
                }
                .layoutPriority(1)
            }
            // While the first page loads the list says so itself; a count of 0 would be wrong.
            if model.fileCatalog != nil || !model.files.isEmpty, !(model.filesBusy && model.files.isEmpty) {
                Text(searching
                     ? LF("files.status.searchResultCount", "%lld results", Int64(count))
                     : LF("files.status.itemCount", "%lld items", Int64(count)))
                    .monospacedDigit()
                    .fixedSize()
                    .layoutPriority(2)
            }
            Spacer(minLength: 8)
            if model.link == .relay {
                HStack(spacing: 6) {
                    Text(L("files.status.directRequired", "Direct connection required for transfers"))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(model.nanoFailure ?? "")
                    if !model.attemptNanoOnReconnect {
                        TextAction(title: L("connection.direct.enable", "Enable Direct Connection")) { model.attemptNanoOnReconnect = true }
                            .fixedSize()
                    } else {
                        TextAction(title: model.nanoConnecting ? L("connection.connectingEllipsis", "Connecting…") : L("common.retry", "Retry"), action: model.retryNano)
                            .disabled(model.nanoConnecting)
                            .fixedSize()
                            .help(L("files.status.retryDirectHelp", "Retry direct connection to your phone"))
                    }
                }
            } else if !selection.isEmpty {
                Text(L("files.status.spaceToPreview", "Press Space to preview"))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .overlay(alignment: .top) { Divider() }
    }

    /// What the preview sheet pages through: the photo grid on screen, in the same order.
    private func previewItems(_ entries: [FileEntry]) -> [PreviewItem] {
        if photos, !model.mediaPhotos.isEmpty {
            return model.mediaPhotos.map { photo in
                var parts = [photo.takenAt.formatted(.dateTime.year().month().day().hour().minute().locale(.autoupdatingCurrent))]
                if photo.size > 0 { parts.append(photo.size.formatted(.byteCount(style: .file))) }
                if let w = photo.width, let h = photo.height { parts.append("\(w)×\(h)") }
                return PreviewItem(
                    id: "\(photo.id)", name: photo.name, details: parts,
                    image: AnyView(Group {
                        if let data = photo.thumbnailData, let image = DecodedImages.thumbnail(of: photo, data: data) {
                            Image(nsImage: image).resizable().scaledToFit()
                        } else {
                            Image(systemName: "photo").font(.system(size: 48)).foregroundStyle(.secondary)
                        }
                    }),
                    canDownload: model.status != nil && !model.fileTransferBusy,
                    download: { model.downloadPhoto(photo) },
                    copyToClipboard: { model.copyPhotoToClipboard(photo) })
            }
        }
        // The file table pages in the order it is sorted; the photo grid in its own order.
        let files = photos ? rows : entries.compactMap(\.file)
        return files.map { file in
            var parts: [String] = []
            if let date = file.modifiedAt { parts.append(fileDate(date)) }
            if file.size > 0 { parts.append(file.size.formatted(.byteCount(style: .file))) }
            return PreviewItem(
                id: file.id, name: file.name,
                details: parts,
                image: AnyView(PhoneFilePreview(file: file, catalog: model.fileCatalog)),
                canDownload: model.canTransferFiles,
                download: { model.download(file) },
                copyToClipboard: photos ? { model.copyFileImageToClipboard(file) } : nil)
        }
    }

    /// Photos grouped by the day they were taken (already newest first), so the grid has landmarks.
    private var photoDays: [(day: Date, photos: [PhonePhoto])] {
        let calendar = Calendar.current
        var days: [(day: Date, photos: [PhonePhoto])] = []
        for photo in model.mediaPhotos {
            let day = calendar.startOfDay(for: photo.takenAt)
            if days.last?.day == day { days[days.count - 1].photos.append(photo) }
            else { days.append((day: day, photos: [photo])) }
        }
        return days
    }

    private var mediaGallery: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 12)], spacing: 12,
                      pinnedViews: [.sectionHeaders]) {
                ForEach(photoDays, id: \.day) { group in
                    Section {
                        ForEach(group.photos) { photo in
                            let photoID = "\(photo.id)"
                            PhotoTile(
                                name: photo.name,
                                enabled: model.status != nil && !model.fileTransferBusy,
                                selecting: selectingPhotos,
                                selected: selectedPhotoIDs.contains(photoID)
                            ) {
                                if let data = photo.thumbnailData, let image = DecodedImages.thumbnail(of: photo, data: data) {
                                    Image(nsImage: image).resizable().scaledToFill()
                                } else {
                                    Image(systemName: "photo").foregroundStyle(.secondary)
                                }
                            } open: {
                                if selectingPhotos { togglePhotoSelection(photoID) }
                                else { preview = photoID }
                            } preview: {
                                preview = photoID
                            } download: {
                                model.downloadPhoto(photo)
                            } copyToClipboard: {
                                model.copyPhotoToClipboard(photo)
                            } toggleSelect: {
                                if selectingPhotos {
                                    togglePhotoSelection(photoID)
                                } else {
                                    selectingPhotos = true
                                    selectedPhotoIDs.insert(photoID)
                                }
                            }
                        }
                    } header: {
                        HStack(alignment: .firstTextBaseline) {
                            Text(dayHeading(group.day)).font(.headline)
                            Text(LF("photos.group.count", "%lld photos", Int64(group.photos.count))).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                        .background(.background)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(LF("photos.group.accessibility", "%1$@, %2$lld photos", dayHeading(group.day), Int64(group.photos.count)))
                        .accessibilityAddTraits(.isHeader)
                    }
                }
            }
            .padding(12)
        }
    }

    private var gallery: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 12)], spacing: 12) {
                ForEach(rows) { file in
                    PhotoTile(
                        name: file.name,
                        enabled: model.canTransferFiles,
                        selecting: selectingPhotos,
                        selected: selectedPhotoIDs.contains(file.id)
                    ) {
                        PhoneFilePreview(file: file, catalog: model.fileCatalog)
                    } open: {
                        if selectingPhotos { togglePhotoSelection(file.id) }
                        else { preview = file.id }
                    } preview: {
                        preview = file.id
                    } download: {
                        model.download(file)
                    } copyToClipboard: {
                        model.copyFileImageToClipboard(file)
                    } toggleSelect: {
                        if selectingPhotos {
                            togglePhotoSelection(file.id)
                        } else {
                            selectingPhotos = true
                            selectedPhotoIDs.insert(file.id)
                        }
                    }
                }
            }
            .padding(12)
        }
        .overlay {
            if rows.isEmpty, !model.filesBusy {
                if let issue = model.fileListIssue {
                    ContentUnavailableView {
                        Label(L("photos.empty.loadFailed", "Could not load photos"), systemImage: "photo.on.rectangle")
                    } description: {
                        Text(issue.detail)
                    } actions: {
                        Button(L("common.retry", "Retry"), action: reload)
                    }
                } else {
                    ContentUnavailableView(L("photos.empty.none", "No Photos to Show"), systemImage: "photo.on.rectangle")
                }
            }
        }
    }

}

/// One row of the file table: a folder (no `file`) or a file in it.
private struct FileEntry: Identifiable {
    let id: String
    let name: String
    let file: PhoneFile?
    /// The folder a folder row opens, or the folder a file sits in.
    let path: [String]
    let modified: Date?
    let size: Int64
    /// Items directly inside a folder; -1 when unknown (search results).
    let items: Int

    var isFolder: Bool { file == nil }
    var modifiedSort: Date { modified ?? .distantPast }
    var sizeSort: Int64 { isFolder ? Int64(items) : size }
}

/// Finder's own icons, so a PDF, a zip and a song look like they do on the Mac.
@MainActor
private enum FileIcons {
    static let folder = NSWorkspace.shared.icon(for: .folder)
    private static var byExtension: [String: NSImage] = [:]

    static func icon(for name: String) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        if let hit = byExtension[ext] { return hit }
        let image = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        byExtension[ext] = image
        return image
    }
}

/// Finder's date column, kept short: today and yesterday by name, this year without the year,
/// older years as a plain date since their time of day rarely matters.
private func fileDate(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return LF("date.todayWithTime", "Today %@", timeText(date)) }
    if calendar.isDateInYesterday(date) { return LF("date.yesterdayWithTime", "Yesterday %@", timeText(date)) }
    if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
        return LF("date.dayWithTime", "%1$@ %2$@", date.formatted(.dateTime.month().day().locale(.autoupdatingCurrent)), timeText(date))
    }
    return date.formatted(.dateTime.year().month(.defaultDigits).day().locale(.autoupdatingCurrent))
}

/// A photo thumbnail. The name lives in the tooltip and the accessibility label, and the download
/// button appears on hover or keyboard focus so a grid of photos is not a grid of buttons.
private struct PhotoTile<Content: View>: View {
    let name: String
    let enabled: Bool
    var selecting = false
    var selected = false
    @ViewBuilder let content: Content
    let open: () -> Void
    let preview: () -> Void
    let download: () -> Void
    let copyToClipboard: () -> Void
    let toggleSelect: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        // The square comes from Color.clear, so the picture fills it and is clipped instead of sizing the cell.
        Button(action: open) {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay { content.frame(maxWidth: .infinity, maxHeight: .infinity) }
                .background(.quaternary)
                .clipShape(RoundedRectangle(cornerRadius: shapeTile, style: .continuous))
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: shapeTile, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: shapeTile, style: .continuous))
        }
        .focusRingButton()
        .accessibilityLabel(
            selecting
                ? (selected ? LF("photos.tile.selectedAccessibility", "%@, selected", name) : LF("photos.tile.unselectedAccessibility", "%@, not selected", name))
                : LF("photos.tile.previewAccessibility", "Preview %@", name)
        )
        .overlay(alignment: .bottomTrailing) {
            if selecting {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Palette.overlayGlyph, selected ? Color.accentColor : Palette.overlayGlyphBaseSoft)
                    .padding(6)
                    .allowsHitTesting(false)
            } else {
                Button(action: download) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 20))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Palette.overlayGlyph, Palette.overlayGlyphBase)
                }
                .focusRingButton(.circle, focus: $focused)
                .disabled(!enabled)
                .padding(6)
                .opacity(hovering || focused ? 1 : 0)
                .accessibilityLabel(LF("photos.tile.downloadOriginalAccessibility", "Download original %@", name))
                .help(L("photos.downloadOriginal", "Download Original"))
            }
        }
        .contextMenu {
            Button(L("files.context.preview", "Preview"), systemImage: "eye", action: preview)
            Button(L("photos.downloadOriginal", "Download Original"), systemImage: "arrow.down.circle", action: download)
                .disabled(!enabled)
            Button(L("photos.context.copyToClipboard", "Copy to Clipboard"), systemImage: "doc.on.doc", action: copyToClipboard)
                .disabled(!enabled)
            Divider()
            Button(
                selecting && selected ? L("photos.context.deselect", "Deselect") : L("photos.toolbar.select", "Select"),
                systemImage: selecting && selected ? "checkmark.circle.fill" : "checkmark.circle",
                action: toggleSelect
            )
        }
        .accessibilityActions {
            Button(L("files.context.preview", "Preview"), action: preview)
            if enabled {
                Button(L("photos.downloadOriginal", "Download Original"), action: download)
                Button(L("photos.context.copyToClipboard", "Copy to Clipboard"), action: copyToClipboard)
            }
        }
        .onHover { hovering = $0 }
        .help(name)
    }
}

private struct PreviewItem: Identifiable {
    let id: String
    let name: String
    let details: [String]
    let image: AnyView
    let canDownload: Bool
    let download: () -> Void
    var copyToClipboard: (() -> Void)? = nil
}

/// Opens from a tile and pages through the grid with the arrow keys. The phone only sends small
/// thumbnails, so "원본 다운로드" is how the full-size file reaches the Mac.
private struct PhotoPreviewSheet: View {
    let model: Model
    let items: [PreviewItem]
    /// Photos arrive as thumbnails, so their download is the "original"; a file is just downloaded.
    var photos = true
    @Binding var selection: String?

    private var index: Int? { items.firstIndex { $0.id == selection } }
    private var item: PreviewItem? { index.map { items[$0] } }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Palette.imageBackdrop
                if let item {
                    item.image
                        .padding(20)
                        .id(item.id)
                        .contextMenu {
                            if let copy = item.copyToClipboard {
                                Button(L("photos.context.copyToClipboard", "Copy to Clipboard"), systemImage: "doc.on.doc", action: copy)
                                    .disabled(!item.canDownload)
                            }
                            Button(photos ? L("photos.downloadOriginal", "Download Original") : L("files.toolbar.download", "Download"),
                                   systemImage: "arrow.down.circle",
                                   action: item.download)
                                .disabled(!item.canDownload)
                        }
                }
                HStack {
                    pager("chevron.left", label: photos ? L("preview.previousPhoto", "Previous Photo") : L("preview.previousFile", "Previous File"), key: .leftArrow, step: -1)
                    Spacer()
                    pager("chevron.right", label: photos ? L("preview.nextPhoto", "Next Photo") : L("preview.nextFile", "Next File"), key: .rightArrow, step: 1)
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item?.name ?? "").font(.headline).lineLimit(1)
                    if let details = item?.details, !details.isEmpty {
                        HStack(spacing: 12) {
                            ForEach(details, id: \.self) { Text($0) }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.downloadTask != nil {
                    ProgressView().controlSize(.small)
                    Button(L("files.toolbar.cancelDownload", "Cancel Download"), action: model.cancelDownload)
                } else if model.fileTransferBusy {
                    ProgressView().controlSize(.small)
                }
                if let saved = model.savedFile, !model.fileTransferBusy, let name = item?.name,
                   saved.deletingPathExtension().lastPathComponent.hasPrefix((name as NSString).deletingPathExtension) {
                    Button(L("common.open", "Open")) { NSWorkspace.shared.open(saved) }
                    Button(L("common.showInFinder", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
                if let copy = item?.copyToClipboard {
                    Button(L("photos.context.copyToClipboard", "Copy to Clipboard"), systemImage: "doc.on.doc", action: copy)
                        .disabled(!(item?.canDownload ?? false))
                }
                Button(photos ? L("photos.downloadOriginal", "Download Original") : L("files.toolbar.download", "Download"), systemImage: "arrow.down.circle") { item?.download() }
                    .disabled(!(item?.canDownload ?? false))
                // Esc closes, as in Quick Look; the accent style is kept for a Return default.
                Button(L("common.close", "Close")) { selection = nil }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
    }

    private func pager(_ symbol: String, label: String, key: KeyEquivalent, step: Int) -> some View {
        let target = index.map { $0 + step }.flatMap { items.indices.contains($0) ? items[$0].id : nil }
        return Button { selection = target } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.regularMaterial, in: Circle())
        }
        .focusRingButton(.circle)
        .keyboardShortcut(key, modifiers: [])
        .accessibilityLabel(label)
        .disabled(target == nil)
        .opacity(target == nil ? 0.3 : 1)
    }
}

private struct PhoneFilePreview: View {
    private static let logger = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Thumbnail")

    private struct Request: Equatable {
        let catalog: ObjectIdentifier?
        let fileID: String
        let checksum: Int64
    }

    let file: PhoneFile
    let catalog: PhoneFileCatalog?
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
                    .accessibilityLabel(LF("preview.accessibility", "Preview: %@", file.name))
            } else {
                Image(nsImage: FileIcons.icon(for: file.name)).resizable().scaledToFit()
                    .frame(maxWidth: 128, maxHeight: 128)
                    .accessibilityHidden(true)
            }
        }
        .task(id: Request(catalog: catalog.map(ObjectIdentifier.init), fileID: file.id, checksum: file.checksum)) {
            image = nil
            let ext = (file.name as NSString).pathExtension
            guard let type = UTType(filenameExtension: ext), type.conforms(to: .image) || type.conforms(to: .movie),
                  let catalog else { return }
            do {
                let bytes = try await catalog.thumbnail(for: file)
                try Task.checkCancellation()
                image = NSImage(data: bytes)
                if image == nil { Self.logger.error("Thumbnail image decoding failed") }
            } catch is CancellationError {
            } catch let PhoneFileError.rejected(status) {
                Self.logger.error("Thumbnail rejected: \(status, privacy: .public)")
            } catch {
                Self.logger.error("Thumbnail request or response failed")
            }
        }
    }
}

// MARK: - App banners

/// macOS draws the posting app's icon on every system notification, so live phone notifications get
/// their own banner that shows the phone app's icon instead.
@MainActor
@Observable
final class BannerCenter {
    struct Banner: Identifiable {
        let id: String
        let item: PhoneNotification
        let appName: String
        let icon: NSImage?
        let isPreview: Bool
    }

    static let width: CGFloat = 376
    static let closeOverhang: CGFloat = 7
    private static let maxBanners = 3

    var banners: [Banner] = []
    /// Shown briefly when a banner dismissal can still be undone outside the main window.
    var floatingUndo: Model.UndoNote?
    /// How far each banner has been pushed right by a two-finger swipe.
    var swipeOffsets: [String: CGFloat] = [:]
    @ObservationIgnored weak var model: Model?
    @ObservationIgnored private var swipe: (id: String, raw: CGFloat, lastStep: CGFloat, decided: Bool)?
    /// Each banner's frame in the panel, top-left origin, so a swipe finds the banner under the pointer.
    @ObservationIgnored var cardFrames: [String: CGRect] = [:]
    private static let log = Logger(subsystem: "dev.seokjong.PhoneLinkMac", category: "Banner")
    @ObservationIgnored private var panel: BannerPanel?
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var hovered: Set<String> = []
    @ObservationIgnored private var editing: Set<String> = []
    @ObservationIgnored private var menuOpen: Set<String> = []
    @ObservationIgnored private var activeMenus: [String: NSMenu] = [:]
    @ObservationIgnored private var pendingSize: CGSize?
    @ObservationIgnored private var sizeUpdateQueued = false

    func show(_ item: PhoneNotification, appName: String, icon: NSImage?, preview: Bool = false) {
        let id = preview ? "preview-\(item.id)" : item.id
        banners.removeAll { $0.id == id }
        banners.insert(Banner(id: id, item: item, appName: appName, icon: icon, isPreview: preview), at: 0)
        while banners.count > Self.maxBanners, let last = banners.last { dismiss(last.id) }
        restartTimer(id)
        present()
    }

    func dismiss(_ id: String) {
        banners.removeAll { $0.id == id }
        timers.removeValue(forKey: id)?.cancel()
        hovered.remove(id)
        editing.remove(id)
        menuOpen.remove(id)
        activeMenus.removeValue(forKey: id)?.cancelTrackingWithoutAnimation()
        swipeOffsets.removeValue(forKey: id)
        cardFrames.removeValue(forKey: id)
        if swipe?.id == id { swipe = nil }
        if banners.isEmpty && floatingUndo == nil { panel?.orderOut(nil) }
    }

    func showUndo(_ note: Model.UndoNote?) {
        floatingUndo = note
        if note != nil {
            present()
        } else if banners.isEmpty {
            panel?.orderOut(nil)
        }
    }

    func dismissAll() {
        for banner in banners { dismiss(banner.id) }
    }

    func setHover(_ id: String, _ value: Bool) {
        if value { hovered.insert(id) } else { hovered.remove(id) }
        restartTimer(id)
    }

    func setEditing(_ id: String, _ value: Bool) {
        if value {
            editing.insert(id)
            panel?.makeKey()
        } else {
            editing.remove(id)
        }
        restartTimer(id)
    }

    func open(_ banner: Banner) {
        dismiss(banner.id)
        model?.pane = .notifications
        NSApp.activate()
        NSApp.windows.first { $0.styleMask.contains(.titled) && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
    }

    func updateSize(_ size: CGSize) {
        guard let panel, panel.isVisible, size.height > 1 else { return }
        // Resizing the panel re-lays out the banners, which reports a size again. Only act on a real
        // change, and apply it on the next turn of the run loop so the two never feed each other.
        guard abs(panel.frame.height - size.height) > 1 || abs(panel.frame.width - size.width) > 1 else { return }
        pendingSize = size
        guard !sizeUpdateQueued else { return }
        sizeUpdateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sizeUpdateQueued = false
            guard let panel = self.panel, panel.isVisible, let size = self.pendingSize else { return }
            if abs(panel.frame.height - size.height) > 1 || abs(panel.frame.width - size.width) > 1 {
                self.place(panel, size: size)
            }
        }
    }

    /// A two-finger swipe to the right on a trackpad closes the banner under the pointer, as it does
    /// on a system notification. It only closes the banner; the notification stays in the list.
    /// Returns true when the event belonged to such a swipe.
    func handleScroll(_ event: NSEvent) -> Bool {
        // Mouse wheels have no phases or precise deltas; leave them alone.
        guard event.hasPreciseScrollingDeltas else { return false }
        // The momentum that follows a swipe has nothing to scroll here.
        if !event.momentumPhase.isEmpty { return true }
        // Movement of the fingers to the right, whichever scroll direction the user has chosen.
        let dx = event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            swipe = nil
            if let id = banner(at: event) { swipe = (id, 0, 0, false) }
            return swipe != nil
        }
        guard var current = swipe else { return false }

        if event.phase.contains(.changed) {
            if !current.decided {
                current.raw += dx
                // Wait for a few points of movement, then keep only a mostly sideways swipe.
                guard abs(current.raw) + abs(dy) > 4 else { swipe = current; return true }
                guard abs(dx) >= abs(dy) else { swipe = nil; return true }
                current.decided = true
            } else {
                current.raw += dx
            }
            current.lastStep = dx
            swipe = current
            // Rightwards it follows the fingers; leftwards it only gives a little.
            swipeOffsets[current.id] = current.raw >= 0 ? current.raw : max(-24, current.raw / 4)
            return true
        }

        if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            swipe = nil
            let offset = swipeOffsets[current.id] ?? 0
            let flicked = current.lastStep > 6 && offset > 24
            Self.log.debug("Banner swipe ended: offset \(Int(offset)) last step \(Int(current.lastStep)) decided \(current.decided)")
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if event.phase.contains(.ended), current.decided, offset > 90 || flicked {
                let id = current.id
                if reduceMotion {
                    // No slide out: the card fades as it is removed.
                    dismiss(id)
                } else {
                    withAnimation(.easeOut(duration: 0.18)) { swipeOffsets[id] = Self.width + 40 }
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(180))
                        self?.dismiss(id)
                    }
                }
            } else {
                // The small bounce is the card's follow-through after the fingers let go.
                withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.2)) { swipeOffsets[current.id] = 0 }
            }
            return true
        }
        return true
    }

    private func banner(at event: NSEvent) -> String? {
        guard let view = panel?.contentView else { return nil }
        let point = view.convert(event.locationInWindow, from: nil)
        let topLeft = CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
        return banners.first { cardFrames[$0.id]?.contains(topLeft) == true }?.id
            ?? banners.first { hovered.contains($0.id) }?.id
    }

    // A banner stays while the pointer is on it, a reply is being typed, or its options menu is open.
    private func restartTimer(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        let seconds = model?.bannerSeconds ?? 15
        guard seconds > 0, !hovered.contains(id), !editing.contains(id), !menuOpen.contains(id),
              banners.contains(where: { $0.id == id }) else { return }
        timers[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.dismiss(id)
        }
    }

    func isPointerInside(_ id: String) -> Bool {
        guard let panel, panel.isVisible, let view = panel.contentView,
              let frame = cardFrames[id] else { return false }
        let windowPoint = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        let viewPoint = view.convert(windowPoint, from: nil)
        let topLeft = CGPoint(x: viewPoint.x, y: view.isFlipped ? viewPoint.y : view.bounds.height - viewPoint.y)
        let hoverRect = CGRect(
            x: frame.minX - Self.closeOverhang,
            y: frame.minY - Self.closeOverhang,
            width: frame.width + Self.closeOverhang,
            height: frame.height + Self.closeOverhang
        )
        return hoverRect.contains(topLeft)
    }

    func presentOptionsMenu(
        for id: String,
        anchorRect: CGRect,
        actions: [(title: String, handler: () -> Void)],
        onDismissOnPhone: @escaping () -> Void
    ) {
        guard let panel, panel.isVisible, let view = panel.contentView else { return }
        let target = BannerMenuTarget()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            let item = NSMenuItem(title: action.title, action: #selector(BannerMenuTarget.invoke(_:)), keyEquivalent: "")
            item.target = target
            item.representedObject = BannerMenuHandler { [weak self] in
                guard let self, self.model?.status != nil,
                      self.banners.contains(where: { $0.id == id }) else { return }
                action.handler()
            }
            menu.addItem(item)
        }
        if !actions.isEmpty {
            menu.addItem(.separator())
        }
        let dismissItem = NSMenuItem(title: L("notification.action.dismissOnPhone", "Dismiss on Phone"), action: #selector(BannerMenuTarget.invoke(_:)), keyEquivalent: "")
        dismissItem.target = target
        dismissItem.representedObject = BannerMenuHandler { [weak self] in
            guard let self, self.model?.status != nil,
                  self.banners.contains(where: { $0.id == id }) else { return }
            onDismissOnPhone()
        }
        menu.addItem(dismissItem)

        menuOpen.insert(id)
        activeMenus[id] = menu
        restartTimer(id)

        let menuWidth = menu.size.width
        let x: CGFloat
        let y: CGFloat
        if anchorRect.width > 0, anchorRect.height > 0 {
            x = max(0, anchorRect.maxX - menuWidth)
            let topY = anchorRect.maxY + 4
            y = view.isFlipped ? topY : view.bounds.height - topY
        } else if let frame = cardFrames[id] {
            x = max(0, frame.maxX - menuWidth - 10)
            let topY = frame.maxY
            y = view.isFlipped ? topY : view.bounds.height - topY
        } else {
            x = 0
            y = view.isFlipped ? view.bounds.height : 0
        }

        withExtendedLifetime(target) {
            _ = menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view)
        }

        activeMenus.removeValue(forKey: id)
        menuOpen.remove(id)
        if banners.contains(where: { $0.id == id }) {
            if isPointerInside(id) {
                hovered.insert(id)
            } else {
                hovered.remove(id)
            }
            restartTimer(id)
        }
    }

    private func present() {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible { place(panel, size: CGSize(width: Self.width, height: 130)) }
        panel.orderFrontRegardless()
    }

    private func place(_ panel: NSPanel, size: CGSize) {
        guard let area = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        panel.setFrame(NSRect(x: area.maxX - size.width, y: area.maxY - size.height,
                              width: size.width, height: size.height), display: true)
    }

    private func makePanel() -> BannerPanel {
        let panel = BannerPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.onScroll = { [weak self] event in self?.handleScroll(event) ?? false }
        let host = NSHostingView(rootView: BannerStack(center: self))
        host.sizingOptions = []
        panel.contentView = host
        return panel
    }
}

final class BannerPanel: NSPanel {
    var onScroll: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, onScroll?(event) == true { return }
        super.sendEvent(event)
    }
}

private struct BannerStack: View {
    let center: BannerCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Each row reserves its close button's overhang, so keep the visible card spacing the same.
        VStack(spacing: 10 - BannerCenter.closeOverhang) {
            if let undo = center.floatingUndo {
                HStack(spacing: 10) {
                    Text(undo.message)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button(L("common.undo", "Undo")) { center.model?.undoPendingDismiss() }
                        .buttonStyle(BannerPillStyle()).focusRing(.capsule)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(width: BannerCenter.width - 32, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: shapeLarge, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: shapeLarge, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                .shadow(color: Palette.shadow.opacity(0.16), radius: 12, y: 6)
                .padding([.top, .leading], BannerCenter.closeOverhang)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
            ForEach(center.banners) { banner in
                BannerCard(center: center, banner: banner)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.leading, 16 - BannerCenter.closeOverhang)
        .padding(.trailing, 16)
        .padding(.top, 10 - BannerCenter.closeOverhang)
        .padding(.bottom, 26)
        .frame(width: BannerCenter.width, alignment: .top)
        .animation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0), value: center.banners.map(\.id))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: center.floatingUndo)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { center.updateSize($0) }
    }
}

private final class BannerMenuHandler {
    let action: @MainActor () -> Void
    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
}

@MainActor
private final class BannerMenuTarget: NSObject {
    @objc func invoke(_ sender: NSMenuItem) {
        (sender.representedObject as? BannerMenuHandler)?.action()
    }
}

/// The grey capsule buttons macOS shows on a notification banner.
private struct BannerPillStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(.fill, in: Capsule())
            .overlay { if configuration.isPressed { Capsule().fill(.fill) } }
            .background(.regularMaterial, in: Capsule())
            .opacity(isEnabled ? 1 : 0.45)
    }
}

private struct BannerCard: View {
    let center: BannerCenter
    let banner: BannerCenter.Banner
    @State private var hovering = false
    @State private var menuOpen = false
    @State private var replying = false
    @State private var replyText = ""
    @State private var optionsButtonFrame: CGRect = .zero
    @FocusState private var replyFocused: Bool
    @FocusState private var controlsFocused: Bool

    private var item: PhoneNotification { banner.item }
    private var swipeOffset: CGFloat { center.swipeOffsets[banner.id] ?? 0 }
    private var canAct: Bool { !banner.isPreview && center.model?.status != nil }
    private var hasActions: Bool { !banner.isPreview }
    private var showsActions: Bool { (hovering || menuOpen || controlsFocused) && hasActions && !replying }

    private var uniqueRegularActions: [PhoneNotification.Action] {
        var seen: Set<Int32> = []
        return item.regularActions.filter { seen.insert($0.index).inserted }
    }

    /// Keep the trailing pill stack to at most 2 rows so it never overflows a short banner card.
    private var usesOverflowMenu: Bool {
        (item.canReply ? 1 : 0) + uniqueRegularActions.count + 1 > 2
    }

    private var overflowRegularActions: [PhoneNotification.Action] {
        item.canReply ? uniqueRegularActions : Array(uniqueRegularActions.dropFirst())
    }

    var body: some View {
        let text = notificationPreview(item)
        let shape = RoundedRectangle(cornerRadius: shapePanel, style: .continuous)
        HStack(alignment: .top, spacing: 12) {
            AppIconView(packageName: item.packageName, image: banner.icon, size: 38, name: banner.appName)
            VStack(alignment: .leading, spacing: 1) {
                Text(notificationTitle(item))
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(banner.appName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !text.isEmpty {
                    Text(text)
                        .font(.body)
                        .lineLimit(3)
                        .padding(.top, 3)
                }
                if replying { replyField }
            }
            Spacer(minLength: 0)
            RelativeTime(date: item.posted)
                .opacity(showsActions ? 0 : 1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: BannerCenter.width - 32, alignment: .leading)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        .contentShape(shape)
        .onTapGesture { center.open(banner) }
        .overlay(alignment: .trailing) {
            // Like the system banner, the actions appear at the trailing edge once the pointer is on it.
            if showsActions { actions.padding(.trailing, 10).transition(.opacity) }
        }
        .shadow(color: Palette.shadow.opacity(0.10), radius: 2, y: 1)
        .shadow(color: Palette.shadow.opacity(0.22), radius: 20, y: 10)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { center.cardFrames[banner.id] = $0 }
        // Keep the floating close button inside the row's hover and hit-test bounds.
        .padding([.top, .leading], BannerCenter.closeOverhang)
        .overlay(alignment: .topLeading) {
            if hovering || replying || menuOpen || controlsFocused { closeButton }
        }
        .contentShape(Rectangle())
        .offset(x: swipeOffset)
        .opacity(1 - 0.7 * min(1, max(0, swipeOffset) / BannerCenter.width))
        .onHover { value in
            withAnimation(.easeOut(duration: 0.12)) { hovering = value }
            center.setHover(banner.id, value)
        }
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            if canAct {
                if item.canReply { Button(L("common.reply", "Reply")) { startReply() } }
                ForEach(uniqueRegularActions, id: \.index) { action in
                    Button(action.title) { performRegularAction(action) }
                }
                Button(L("notification.action.dismissOnPhone", "Dismiss on Phone")) { dismissOnPhone() }
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if usesOverflowMenu {
                if item.canReply {
                    Button(L("common.reply", "Reply")) { startReply() }
                } else if let primary = uniqueRegularActions.first {
                    Button(primary.title) { performRegularAction(primary) }
                }
                Button(action: openOptionsMenu) {
                    HStack(spacing: 4) {
                        Text(L("banner.options", "Options"))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { optionsButtonFrame = $0 }
                .accessibilityLabel(L("banner.options", "Options"))
            } else {
                if item.canReply {
                    Button(L("common.reply", "Reply")) { startReply() }
                } else if let action = uniqueRegularActions.first {
                    Button(action.title) { performRegularAction(action) }
                }
                Button(L("common.clear", "Clear")) { dismissOnPhone() }
            }
        }
        .buttonStyle(BannerPillStyle()).focusRing(.capsule)
        .focused($controlsFocused)
        .disabled(!canAct)
    }

    private func performRegularAction(_ action: PhoneNotification.Action) {
        center.model?.notificationAction(item.id, actionIndex: action.index)
        center.dismiss(banner.id)
    }

    private func dismissOnPhone() {
        center.model?.scheduleDismiss([item.id], fromBanner: true)
        center.dismiss(banner.id)
    }

    private func openOptionsMenu() {
        menuOpen = true
        center.presentOptionsMenu(
            for: banner.id,
            anchorRect: optionsButtonFrame,
            actions: overflowRegularActions.map { action in
                (title: action.title, handler: { performRegularAction(action) })
            },
            onDismissOnPhone: { dismissOnPhone() }
        )
        let inside = center.isPointerInside(banner.id)
        withAnimation(.easeOut(duration: 0.12)) {
            menuOpen = false
            hovering = inside
        }
    }

    private var replyField: some View {
        HStack(spacing: 8) {
            TextField(L("common.reply", "Reply"), text: $replyText)
                .textFieldStyle(.roundedBorder)
                .focused($replyFocused)
                .onSubmit(sendReply)
                .onExitCommand(perform: cancelReply)
            Button(L("common.send", "Send"), action: sendReply)
                .disabled(replyText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .controlSize(.small)
        .padding(.top, 6)
    }

    private var closeButton: some View {
        Button { center.dismiss(banner.id) } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .frame(width: 20, height: 20)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Palette.floatingEdge, lineWidth: 0.5))
                .contentShape(Circle())
        }
        .focusRingButton(.circle)
        .accessibilityLabel(L("common.close", "Close"))
    }

    private func startReply() {
        replying = true
        center.setEditing(banner.id, true)
        Task { replyFocused = true }
    }

    private func cancelReply() {
        replying = false
        replyText = ""
        center.setEditing(banner.id, false)
    }

    private func sendReply() {
        let reply = replyText.trimmingCharacters(in: .whitespaces)
        guard !reply.isEmpty else { return }
        center.model?.notificationAction(item.id, reply: reply)
        center.dismiss(banner.id)
    }
}
