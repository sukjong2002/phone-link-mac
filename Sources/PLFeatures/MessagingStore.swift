import CryptoKit
import Foundation
import PLAuth
import PLWire

package enum MessagingKind: String, Codable, CaseIterable {
    case sms, mms, conversation, subscription
    case rcsChat = "rcs_chat"
    case rcsFileTransfer = "rcs_filetransfer"
    case rcsConversation = "rcs_conversation"

    var isRCS: Bool {
        switch self {
        case .rcsChat, .rcsFileTransfer, .rcsConversation: true
        case .sms, .mms, .conversation, .subscription: false
        }
    }

    static var baseCases: [MessagingKind] { [.sms, .mms, .conversation, .subscription] }
    static func activeCases(rcsEnabled: Bool) -> [MessagingKind] {
        rcsEnabled ? allCases : baseCases
    }

    var wirePrefix: String {
        switch self {
        case .sms: "messagingSms"
        case .mms: "messagingMms"
        case .conversation: "messagingConversation"
        case .subscription: "messagingSubscription"
        case .rcsChat: "messagingRcsChat"
        case .rcsFileTransfer: "messagingRcsFileTransfer"
        case .rcsConversation: "messagingRcsConversation"
        }
    }

    var metadataResponseKey: String {
        self == .rcsFileTransfer ? "messagingRcsFileTransferChecksums" : wirePrefix + "Ids"
    }

    var group: String {
        switch self {
        case .sms: "smsMessages"
        case .mms: "mmsMessages"
        case .conversation: "conversations"
        case .subscription: "subscriptions"
        case .rcsChat: "rcsChats"
        case .rcsFileTransfer: "rcsFileTransfers"
        case .rcsConversation: "rcsConversations"
        }
    }

    var rowID: String {
        switch self {
        case .sms, .mms, .rcsChat, .rcsFileTransfer: "messageIds"
        case .conversation, .subscription, .rcsConversation: "ids"
        }
    }
}

package struct MessagingState: Codable, Sendable {
    var conversations: [Int64: PhoneConversation] = [:]
    var rcsConversations: [Int64: PhoneConversation] = [:]
    package var messages: [PhoneMessage.ID: PhoneMessage] = [:]
    var canonicalAddresses: [String: String] = [:]
    var subscriptions: [Int64: Data] = [:]
    var checksums: [MessagingKind: [Int64: Int64]] = [:]
    package var current: [MessagingKind: Int64] = [:]
    package var messagingCapabilities: Int32?

    package init() {}

    enum CodingKeys: String, CodingKey {
        case conversations, rcsConversations, messages, canonicalAddresses, subscriptions, checksums, current, messagingCapabilities
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversations = try c.decodeIfPresent([Int64: PhoneConversation].self, forKey: .conversations) ?? [:]
        rcsConversations = try c.decodeIfPresent([Int64: PhoneConversation].self, forKey: .rcsConversations) ?? [:]
        messages = try c.decodeIfPresent([PhoneMessage.ID: PhoneMessage].self, forKey: .messages) ?? [:]
        canonicalAddresses = try c.decodeIfPresent([String: String].self, forKey: .canonicalAddresses) ?? [:]
        subscriptions = try c.decodeIfPresent([Int64: Data].self, forKey: .subscriptions) ?? [:]
        checksums = try c.decodeIfPresent([MessagingKind: [Int64: Int64]].self, forKey: .checksums) ?? [:]
        current = try c.decodeIfPresent([MessagingKind: Int64].self, forKey: .current) ?? [:]
        messagingCapabilities = try c.decodeIfPresent(Int32.self, forKey: .messagingCapabilities)
    }

    package var snapshot: (conversations: [PhoneConversation], messages: [PhoneMessage]) {
        let byThread = Dictionary(grouping: messages.values, by: \.threadId)
        let threads = Set(conversations.keys).union(rcsConversations.keys).union(byThread.keys)
        let rows = threads.map { id -> PhoneConversation in
            let existing = conversations[id] ?? rcsConversations[id]
            let records = byThread[id] ?? []
            let latest = records.max {
                ($0.date, $0.id.value, $0.id.isMMS ? 1 : ($0.id.isRCS ? 2 : 0)) <
                ($1.date, $1.id.value, $1.id.isMMS ? 1 : ($1.id.isRCS ? 2 : 0))
            }
            let recipients = existing?.recipientIds ?? []
            var addresses = recipients.compactMap { canonicalAddresses[$0] }
            if addresses.isEmpty { addresses = existing?.addresses ?? [] }
            if addresses.isEmpty, let rcsAddrs = rcsConversations[id]?.addresses, !rcsAddrs.isEmpty {
                addresses = rcsAddrs
            }
            if addresses.isEmpty, let latest, !latest.address.isEmpty { addresses = [latest.address] }
            return PhoneConversation(id: id, recipientIds: recipients, addresses: addresses, latestMessage: latest,
                unreadCount: records.count(where: { !$0.isRead && !$0.isOutgoing }))
        }.sorted {
            ($0.latestMessage?.date ?? .distantPast, $0.id) > ($1.latestMessage?.date ?? .distantPast, $1.id)
        }
        return (rows, messages.values.sorted { ($0.date, $0.id.value) < ($1.date, $1.id.value) })
    }

    package mutating func markThreadRead(_ threadId: Int64) -> Bool {
        var changed = false
        for (id, message) in messages where message.threadId == threadId && !message.isRead && !message.isOutgoing {
            messages[id] = PhoneMessage(
                id: message.id.value,
                threadId: message.threadId,
                address: message.address,
                body: message.body,
                date: message.date,
                isOutgoing: message.isOutgoing,
                isRead: true,
                isMMS: message.id.isMMS,
                isRCS: message.isRCS,
                attachments: message.attachments,
                mediaAttachments: message.mediaAttachments,
                bodyPlaceholder: message.bodyPlaceholder
            )
            changed = true
        }
        return changed
    }
}

package struct MessagingStore: Sendable {
    private let key: SymmetricKey
    private let url: URL

    package init(enrollment: Enrollment, directory: URL? = nil) throws {
        guard let partner = enrollment.partnerID else { throw EnrollmentError.notEnrolled }
        key = enrollment.messagingStorageKey
        let folder = try directory ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("PhoneLinkMac", isDirectory: true)
            .appendingPathComponent("Messaging", isDirectory: true)
        let name = SHA256.hash(data: Data((enrollment.deviceID + ":" + partner.lowercased()).utf8))
            .map { String(format: "%02x", $0) }.joined()
        url = folder.appendingPathComponent(name).appendingPathExtension("sealed")
    }

    package func load() throws -> MessagingState {
        guard FileManager.default.fileExists(atPath: url.path) else { return MessagingState() }
        let bytes = try Data(contentsOf: url)
        let payload = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
        return try JSONDecoder().decode(MessagingState.self, from: payload)
    }

    package func save(_ value: MessagingState) throws {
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

package struct MessagingBatch {
    enum Invalid: Error {
        case group(String)
        case length(group: String, expected: Int, actual: Int)
    }

    var rows: [MessagingKind: [Int64]] = [:]
    var cursors: [MessagingKind: Int64]?
    let fields: [String: LegacyValue]

    package init(_ fields: [String: LegacyValue]) throws {
        self.fields = fields
        for kind in MessagingKind.allCases {
            guard let group = fields[kind.group] else { continue }
            guard case let .set(entries) = group else { throw Invalid.group(kind.group) }
            let columns = try Self.map(entries)
            let idValue = kind == .rcsConversation ? (columns["threadIds"] ?? columns["ids"]) : columns[kind.rowID]
            guard case let .int64s(ids)? = idValue else { throw Invalid.group(kind.group) }
            let required: [String]
            switch kind {
            case .sms: required = ["threadIds", "dates", "fromAddresses", "bodies", "readFlags"]
            case .mms: required = ["threadIds", "dates", "subjects", "messageBoxTypes", "readFlags"]
            case .conversation, .rcsConversation: required = ["recipientIds"]
            case .subscription: required = []
            case .rcsChat: required = ["threadIds", "dates", "fromAddresses", "readFlags"]
            case .rcsFileTransfer: required = ["threadIds", "dates", "fromAddresses", "readFlags"]
            }
            for key in required where columns[key] == nil && !ids.isEmpty { throw Invalid.group(kind.group) }
            for (name, column) in columns where name != kind.rowID && name != "threadIds" && name != "ids" && name != "canonicalAddresses" {
                if (kind == .rcsChat || kind == .rcsFileTransfer), (name == "readFlags" || name == "isUserActionRequired"),
                   case let .bytes(flags) = column {
                    if flags.count != ids.count {
                        throw Invalid.length(group: kind.group, expected: ids.count, actual: flags.count)
                    }
                    continue
                }
                if let count = Self.count(column), count != ids.count {
                    throw Invalid.length(group: kind.group, expected: ids.count, actual: count)
                }
            }
            if kind == .rcsChat && !ids.isEmpty && columns["bodyTexts"] == nil && columns["bodies"] == nil {
                throw Invalid.group(kind.group)
            }
            for key in required {
                guard let column = columns[key] else { continue }
                switch (key, column) {
                case ("threadIds", .int64s), ("dates", .int64s), ("fromAddresses", .strings),
                     ("bodies", .strings), ("readFlags", .bools), ("subjects", .strings),
                     ("messageBoxTypes", .int32s), ("recipientIds", .strings): break
                case ("readFlags", .bytes) where kind == .rcsChat || kind == .rcsFileTransfer: break
                default: throw Invalid.group(kind.group)
                }
            }
            if kind == .rcsConversation, let nestedAddrs = columns["canonicalAddresses"] {
                guard case let .set(entries) = nestedAddrs else { throw Invalid.group("canonicalAddresses") }
                let addrCols = try Self.map(entries)
                let addrIDs = addrCols["ids"]
                let addrValid: Bool
                if case let .strings(ids)? = addrIDs, case let .strings(values)? = addrCols["addresses"], ids.count == values.count {
                    addrValid = true
                } else if case let .int64s(ids)? = addrIDs, case let .strings(values)? = addrCols["addresses"], ids.count == values.count {
                    addrValid = true
                } else {
                    addrValid = false
                }
                guard addrValid else { throw Invalid.group("canonicalAddresses") }
            }
            rows[kind] = ids
        }
        if let addresses = fields["canonicalAddresses"] {
            guard case let .set(entries) = addresses else { throw Invalid.group("canonicalAddresses") }
            let columns = try Self.map(entries)
            guard case let .strings(ids)? = columns["ids"],
                  case let .strings(values)? = columns["addresses"], ids.count == values.count else {
                throw Invalid.group("canonicalAddresses")
            }
        }
        if let parts = fields["mmsParts"] {
            guard case let .set(entries) = parts else { throw Invalid.group("mmsParts") }
            let columns = try Self.map(entries)
            guard case let .int64s(ids)? = columns["messageIds"] else { throw Invalid.group("mmsParts") }
            for column in columns.values {
                if let count = Self.count(column), count != ids.count {
                    throw Invalid.length(group: "mmsParts", expected: ids.count, actual: count)
                }
            }
            // The phone can advertise attachment sizes without including the bytes.
            // This view uses the aligned attachment types and text columns.
        }
        if let sequences = fields["sequenceNumbers"] {
            guard case let .set(entries) = sequences else { throw WireError.malformed }
            cursors = Dictionary(uniqueKeysWithValues: try Self.map(entries).compactMap { key, value in
                guard let kind = MessagingKind(rawValue: key), case let .int64(cursor) = value, cursor != -1 else { return nil }
                return (kind, cursor)
            })
        }
    }

    static func map(_ entries: [ValueEntry]) throws -> [String: LegacyValue] {
        var result: [String: LegacyValue] = [:]
        for entry in entries {
            guard result.updateValue(entry.value, forKey: entry.key) == nil else { throw WireError.malformed }
        }
        return result
    }

    static func count(_ column: LegacyValue) -> Int? {
        switch column {
        case let .strings(values): values.count
        case let .int64s(values): values.count
        case let .int32s(values): values.count
        case let .bools(values): values.count
        default: nil
        }
    }

    static func subscriptionRow(_ columns: [String: LegacyValue], index: Int) throws -> Data {
        let row = columns.compactMap { name, column -> ValueEntry? in
            switch column {
            case let .strings(values): .init(name, .string(values[index]))
            case let .int64s(values): .init(name, .int64(values[index]))
            case let .int32s(values): .init(name, .int32(values[index]))
            case let .bools(values): .init(name, .bool(values[index]))
            default: nil
            }
        }
        return try ValueSet.encode(row)
    }
}

package struct MessagingPending {
    package var remaining: [MessagingKind: Set<Int64>] = [:]
    var advertisedChecksums: [MessagingKind: [Int64: Int64]] = [:]
    var batches: [MessagingBatch] = []
    package var cursors: [MessagingKind: Int64]?
    var storedBytes = 0

    package init() {}

    package var finished: Bool {
        [.sms, .mms, .rcsChat, .rcsFileTransfer, .conversation, .rcsConversation].allSatisfy {
            remaining[$0]?.isEmpty != false
        }
    }

    package mutating func append(_ batch: MessagingBatch, bytes: Int) throws {
        guard bytes <= 2 * wireLimit - storedBytes, batches.count < 1024 else { throw WireError.limitExceeded }
        batches.append(batch)
        storedBytes += bytes
        for (kind, rows) in batch.rows { remaining[kind]?.subtract(rows) }
        if let values = batch.cursors {
            cursors = (cursors ?? [:]).merging(values) { _, latest in latest }
        }
    }
}

package struct MessageSendTracker: Sendable {
    private var ids: [Int64: String] = [:]
    private var timestamps: [String: Date] = [:]

    package init() {}

    package mutating func register(tempId: String, now: Date = .now) -> Int64 {
        timestamps = timestamps.filter { now.timeIntervalSince($0.value) < 600 }
        ids = ids.filter { timestamps[$0.value] != nil && $0.value != tempId }
        var localId = Int64.random(in: 1...0x7fffffff)
        while ids[localId] != nil { localId = Int64.random(in: 1...0x7fffffff) }
        ids[localId] = tempId
        timestamps[tempId] = now
        return localId
    }

    package mutating func applyMessageAck(_ fields: [String: LegacyValue]) throws -> (ack: (tempId: String, id: Int64)?, response: Data) {
        let vector = fields["correlationVector"] ?? .string("")
        guard case let .string(idStr)? = fields["id"],
              case let .string(tempId)? = fields["tempId"],
              !tempId.isEmpty, let id = Int64(idStr) else {
            let response = try ValueSet.encode([
                .init("correlationVector", vector),
                .init("contentType", .string("messageAck")),
                .init("result", .int32(1))
            ])
            return (nil, response)
        }
        let matched = timestamps.removeValue(forKey: tempId) != nil
        if matched {
            ids = ids.filter { $0.value != tempId }
        }
        let response = try ValueSet.encode([
            .init("correlationVector", vector),
            .init("contentType", .string("messageAck")),
            .init("result", .int32(0))
        ])
        return (matched ? (tempId, id) : nil, response)
    }

    package mutating func applyBatchAcks(_ fields: [String: LegacyValue]) throws -> [(tempId: String, id: Int64)] {
        guard case let .set(entries)? = fields["acks"],
              case let .int64s(ackIDs)? = try MessagingBatch.map(entries)["ids"] else { return [] }
        var confirmed: [(tempId: String, id: Int64)] = []
        for id in ackIDs {
            guard let tempId = ids.removeValue(forKey: id) else { continue }
            timestamps.removeValue(forKey: tempId)
            confirmed.append((tempId, id))
        }
        return confirmed
    }
}
