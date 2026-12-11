import Foundation
import PLWire

package struct ClipboardPublications {
    private struct Entry {
        let id: Data
        let content: ClipboardContent
        let expires: ContinuousClock.Instant
    }

    private var entries: [Entry] = []

    package init() {}

    package mutating func insert(_ content: ClipboardContent, id: Data, now: ContinuousClock.Instant = .now) {
        entries.removeAll { $0.expires <= now || $0.id == id }
        // Images can be megabytes; keep at most one so older ones are not held in memory.
        if content.image != nil { entries.removeAll { $0.content.image != nil } }
        if entries.count == 4 { entries.removeFirst() }
        entries.append(Entry(id: id, content: content, expires: now + .seconds(30)))
    }

    package mutating func content(for id: Data, now: ContinuousClock.Instant = .now) -> ClipboardContent? {
        entries.removeAll { $0.expires <= now }
        return entries.first { $0.id == id }?.content
    }
}

/// A phone clipboard publication carried from a session that dropped before acknowledging it.
public struct PendingClipboard: Equatable, Sendable {
    public static let lifetime: Duration = .seconds(120)
    public let id: String
    public let receivedAt: ContinuousClock.Instant

    public init(id: String, receivedAt: ContinuousClock.Instant = .now) {
        self.id = id
        self.receivedAt = receivedAt
    }

    public func isFresh(at now: ContinuousClock.Instant = .now) -> Bool {
        now - receivedAt <= Self.lifetime
    }
}

package struct ClipboardReception {
    private var latestID: String?
    private var currentRequest = UUID()

    package init() {}

    package mutating func start(_ id: String) -> UUID? {
        guard latestID != id else { return nil }
        latestID = id
        currentRequest = UUID()
        return currentRequest
    }

    package func isCurrent(_ request: UUID) -> Bool {
        request == currentRequest
    }

    package mutating func failed(_ request: UUID) {
        if isCurrent(request) { latestID = nil }
    }
}

/// Clipboard content received from the phone. `html` is set when the phone offered a `TEXT_HTML`
/// item; `image` holds the encoded bytes of an `IMAGE` item as the phone sent them.
public struct ClipboardContent: Equatable, Sendable {
    /// The largest encoded image either side accepts; the transport limit is 16 MB.
    public static let imageLimit = 12 * 1024 * 1024
    /// The size the phone scales its own clipboard images to before sending; the Mac matches it so
    /// a reply stays short over Nano, which sends 1 KB pieces one at a time.
    public static let outgoingImageTarget = 1024 * 1024

    public let plain: String?
    public let html: String?
    public let image: Data?

    public init(plain: String? = nil, html: String? = nil, image: Data? = nil) {
        self.plain = plain
        self.html = html
        self.image = image
    }
}

package enum ClipboardItems {
    package static let plainLimit = 32768
    package static let htmlLimit = 262_144
    package static let imageLimit = ClipboardContent.imageLimit

    /// Picks the plain, HTML and image items from a `ClipboardResponseMessage`. The summary lists
    /// each item's type and size only, never its contents.
    package static func content(_ fields: [Proto.Field]) -> (content: ClipboardContent?, summary: String) {
        var plain: String?
        var html: String?
        var image: Data?
        var parts: [String] = []
        for field in fields where field.number == 1 {
            guard case let .bytes(item) = field.value, let values = try? Proto.decode(item) else {
                parts.append("undecodable")
                continue
            }
            let type = values.integer(1) ?? 0
            let text = values.bytes(2)
            let bytes = values.bytes(3)
            parts.append("type=\(type) text=\(text?.count ?? -1) image=\(bytes?.count ?? -1)")
            if type == 1 {
                if image == nil, let bytes, !bytes.isEmpty, bytes.count <= imageLimit { image = bytes }
                continue
            }
            guard let text, let string = String(data: text, encoding: .utf8), !string.isEmpty else { continue }
            switch type {
            case 2 where plain == nil && text.count <= plainLimit: plain = string
            case 3 where html == nil && text.count <= htmlLimit: html = string
            default: break
            }
        }
        let summary = parts.isEmpty ? "no items" : parts.joined(separator: "; ")
        if plain == nil, let html {
            let derived = plainText(fromHTML: html)
            if !derived.isEmpty, derived.utf8.count <= plainLimit { plain = derived }
        }
        guard plain != nil || image != nil else { return (nil, summary) }
        return (ClipboardContent(plain: plain, html: plain == nil ? nil : html, image: image), summary)
    }
    /// A small HTML-to-text fallback used when the phone sends only an HTML item.
    package static func plainText(fromHTML html: String) -> String {
        var text = html
        for pattern in ["(?is)<(script|style)\\b.*?</\\1\\s*>", "(?is)<!--.*?-->"] {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</(p|div|li|tr|h[1-6])\\s*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        let entities = ["&nbsp;": " ", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: "[ \\t]+\\n", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
