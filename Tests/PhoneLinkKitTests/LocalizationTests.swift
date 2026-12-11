import Foundation
import PLAuth
import PLFeatures
import PLNano
import PLRelay
import PLWire

private struct L10nTestFailure: Error, CustomStringConvertible {
    let description: String
}

private func unwrap<T>(_ value: T?, _ message: String = "", line: UInt = #line) throws -> T {
    guard let value else {
        throw L10nTestFailure(description: message.isEmpty ? "Missing value at line \(line)" : "\(message) (line \(line))")
    }
    return value
}

private func equal<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: UInt = #line) throws {
    guard actual == expected else {
        let prefix = message.isEmpty ? "Mismatch" : message
        throw L10nTestFailure(description: "\(prefix) at line \(line): got \(actual), expected \(expected)")
    }
}

private func expect(_ condition: Bool, _ message: String, line: UInt = #line) throws {
    guard condition else { throw L10nTestFailure(description: "\(message) (line \(line))") }
}

extension WireTests {
    func testLocalizationCatalogsAndRuntime() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let resources = repoRoot.appendingPathComponent("Resources", isDirectory: true)

        // 1. Info.plist language metadata
        let infoData = try Data(contentsOf: repoRoot.appendingPathComponent("Info.plist"))
        let infoPlist = try unwrap(
            PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any]
        )
        try equal(infoPlist["CFBundleDevelopmentRegion"] as? String, "en")
        try equal(infoPlist["CFBundleLocalizations"] as? [String], ["en", "ko"])

        // 2. Parse all 6 .lproj files and check duplicate keys + parity
        func loadStrings(_ relative: String) throws -> [String: String] {
            let url = resources.appendingPathComponent(relative)
            let text = try String(contentsOf: url, encoding: .utf8)
            var seen = Set<String>()
            let keyRegex = try NSRegularExpression(pattern: #"^"((?:\\.|[^"\\])*)"\s*="#, options: [.anchorsMatchLines])
            let ns = text as NSString
            for match in keyRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let rawKey = ns.substring(with: match.range(at: 1))
                try expect(seen.insert(rawKey).inserted, "Duplicate key \(rawKey) in \(relative)")
            }
            let data = try Data(contentsOf: url)
            return try unwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
            )
        }

        func loadStringsDict(_ relative: String) throws -> [String: [String: Any]] {
            let url = resources.appendingPathComponent(relative)
            let data = try Data(contentsOf: url)
            return try unwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Any]]
            )
        }

        let enInfo = try loadStrings("en.lproj/InfoPlist.strings")
        let koInfo = try loadStrings("ko.lproj/InfoPlist.strings")
        try equal(Set(enInfo.keys), Set(koInfo.keys))
        try expect(enInfo["NSContactsUsageDescription"]?.isEmpty == false, "Missing en NSContactsUsageDescription")
        try expect(enInfo["NSLocalNetworkUsageDescription"]?.isEmpty == false, "Missing en NSLocalNetworkUsageDescription")

        let enStrings = try loadStrings("en.lproj/Localizable.strings")
        let koStrings = try loadStrings("ko.lproj/Localizable.strings")
        try equal(Set(enStrings.keys), Set(koStrings.keys))

        let enDict = try loadStringsDict("en.lproj/Localizable.stringsdict")
        let koDict = try loadStringsDict("ko.lproj/Localizable.stringsdict")
        try equal(Set(enDict.keys), Set(koDict.keys))

        // No overlap between Localizable.strings and Localizable.stringsdict
        try expect(Set(enStrings.keys).isDisjoint(with: Set(enDict.keys)), "Overlapping keys between .strings and .stringsdict")

        // Format specifier parity for every Localizable.strings entry
        let specRegex = try NSRegularExpression(pattern: #"%(\d+\$)?(?:ll|l)?([@duf]|lld|llu)"#)
        func specifiers(in template: String) -> [String] {
            let ns = template as NSString
            var found: [(Int, String)] = []
            var implicitIndex = 1
            for match in specRegex.matches(in: template, range: NSRange(location: 0, length: ns.length)) {
                let posRange = match.range(at: 1)
                let typeRange = match.range(at: 2)
                let full = ns.substring(with: match.range)
                let typeToken = full.hasSuffix("lld") ? "lld" : (full.hasSuffix("llu") ? "llu" : ns.substring(with: typeRange))
                let index: Int
                if posRange.location != NSNotFound {
                    let posText = ns.substring(with: posRange).dropLast()
                    index = Int(posText) ?? implicitIndex
                } else {
                    index = implicitIndex
                    implicitIndex += 1
                }
                found.append((index, typeToken))
            }
            return found.sorted { $0.0 < $1.0 }.map { "\($0.0):\($0.1)" }
        }

        for (key, enVal) in enStrings {
            let koVal = try unwrap(koStrings[key])
            try expect(!enVal.isEmpty, "Empty EN value for \(key)")
            try expect(!koVal.isEmpty, "Empty KO value for \(key)")
            try equal(specifiers(in: enVal), specifiers(in: koVal), "Format specifier mismatch for \(key)")
        }

        // Validate .stringsdict structure (variable references, rules, value types)
        let varRefRegex = try NSRegularExpression(pattern: #"%(\d+\$)?#@([^@]+)@"#)
        for (lang, dict) in [("en", enDict), ("ko", koDict)] {
            for (key, entry) in dict {
                let formatKey = try unwrap(entry["NSStringLocalizedFormatKey"] as? String)
                let ns = formatKey as NSString
                let matches = varRefRegex.matches(in: formatKey, range: NSRange(location: 0, length: ns.length))
                try expect(!matches.isEmpty, "Missing plural variable reference in \(lang) \(key)")
                for m in matches {
                    let varName = ns.substring(with: m.range(at: 2))
                    let varDict = try unwrap(entry[varName] as? [String: Any])
                    try equal(varDict["NSStringFormatSpecTypeKey"] as? String, "NSStringPluralRuleType")
                    try equal(varDict["NSStringFormatValueTypeKey"] as? String, "lld")
                    let other = try unwrap(varDict["other"] as? String)
                    try expect(!other.isEmpty, "Empty 'other' rule in \(lang) \(key)")
                    if lang == "en" {
                        let one = try unwrap(varDict["one"] as? String)
                        try expect(!one.isEmpty, "Empty 'one' rule in en \(key)")
                    }
                }
            }
        }

        // 3. Scan Sources/ for all referenced localization keys and ensure 100% coverage & zero dead keys
        let sourcesRoot = repoRoot.appendingPathComponent("Sources", isDirectory: true)
        let callRegex = try NSRegularExpression(pattern: #"\b(?:PLL10n\.(?:string|format)|L|LF)\(\s*"([^"]+)""#)
        var referencedKeys = Set<String>()
        if let enumerator = FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                let ns = content as NSString
                for match in callRegex.matches(in: content, range: NSRange(location: 0, length: ns.length)) {
                    referencedKeys.insert(ns.substring(with: match.range(at: 1)))
                }
            }
        }
        let allCatalogKeys = Set(enStrings.keys).union(enDict.keys)
        try equal(referencedKeys, allCatalogKeys, "Mismatch between code-referenced keys and localization catalogs")

        // 4. Runtime bundle lookup & plural rendering for en and ko (0, 1, 2, 1000, multi-arg)
        func makeTempBundle(lang: String) throws -> (URL, Bundle) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("PhoneLinkL10nTest-\(lang)-\(UUID().uuidString).bundle", isDirectory: true)
            let lproj = dir.appendingPathComponent("Contents/Resources/\(lang).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>CFBundleIdentifier</key><string>dev.seokjong.PhoneLinkMac.l10ntest.\(lang)</string>
              <key>CFBundleDevelopmentRegion</key><string>\(lang)</string>
              <key>CFBundleLocalizations</key><array><string>\(lang)</string></array>
            </dict></plist>
            """
            try plist.write(to: dir.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
            for file in ["InfoPlist.strings", "Localizable.strings", "Localizable.stringsdict"] {
                try FileManager.default.copyItem(
                    at: resources.appendingPathComponent("\(lang).lproj/\(file)"),
                    to: lproj.appendingPathComponent(file)
                )
            }
            return (dir, try unwrap(Bundle(url: dir)))
        }

        let (enDir, enBundle) = try makeTempBundle(lang: "en")
        let (koDir, koBundle) = try makeTempBundle(lang: "ko")
        defer {
            try? FileManager.default.removeItem(at: enDir)
            try? FileManager.default.removeItem(at: koDir)
        }

        let enLocale = Locale(identifier: "en_US")
        let koLocale = Locale(identifier: "ko_KR")

        try equal(PLL10n.string("tab.settings", fallback: "fallback", bundle: enBundle), "Settings")
        try equal(PLL10n.string("tab.settings", fallback: "fallback", bundle: koBundle), "설정")

        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: enLocale, Int64(0)), "0 items")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: enLocale, Int64(1)), "1 item")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: enLocale, Int64(2)), "2 items")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: enLocale, Int64(1000)), "1,000 items")

        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: koBundle, locale: koLocale, Int64(0)), "항목 0개")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: koBundle, locale: koLocale, Int64(1)), "항목 1개")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: koBundle, locale: koLocale, Int64(2)), "항목 2개")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: koBundle, locale: koLocale, Int64(1000)), "항목 1,000개")

        try equal(
            PLL10n.format("notice.savedMore", fallback: "%1$@ and %2$lld others", bundle: enBundle, locale: enLocale, "photo.jpg", Int64(1)),
            "photo.jpg and 1 other"
        )
        try equal(
            PLL10n.format("notice.savedMore", fallback: "%1$@ and %2$lld others", bundle: enBundle, locale: enLocale, "photo.jpg", Int64(3)),
            "photo.jpg and 3 others"
        )
        try equal(
            PLL10n.format("notice.savedMore", fallback: "%1$@ and %2$lld others", bundle: koBundle, locale: koLocale, "photo.jpg", Int64(3)),
            "photo.jpg 외 3개"
        )
        try equal(
            PLL10n.format("messages.accessibility.sentWithAttachments", fallback: "Sent message, %1$@: %2$@, %3$lld attachments", bundle: enBundle, locale: enLocale, "3:00 PM", "Hello", Int64(1)),
            "Sent message, 3:00 PM: Hello, 1 attachment"
        )
        try equal(
            PLL10n.format("messages.accessibility.sentWithAttachments", fallback: "Sent message, %1$@: %2$@, %3$lld attachments", bundle: enBundle, locale: enLocale, "3:00 PM", "Hello", Int64(2)),
            "Sent message, 3:00 PM: Hello, 2 attachments"
        )

        // Cross-locale plurals: English bundle with ko_KR format locale must still pick English 'one' vs 'other'
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: koLocale, Int64(1)), "1 item")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: koLocale, Int64(2)), "2 items")
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: enBundle, locale: koLocale, Int64(1000)), "1,000 items")
        try equal(
            PLL10n.format("notice.savedMore", fallback: "%1$@ and %2$lld others", bundle: enBundle, locale: koLocale, "photo.jpg", Int64(1)),
            "photo.jpg and 1 other"
        )
        try equal(
            PLL10n.format("messages.accessibility.sentWithAttachments", fallback: "Sent message, %1$@: %2$@, %3$lld attachments", bundle: enBundle, locale: koLocale, "3:00 PM", "Hello", Int64(1)),
            "Sent message, 3:00 PM: Hello, 1 attachment"
        )
        // Korean bundle with en_US format locale
        try equal(PLL10n.format("files.folder.itemCount", fallback: "%lld items", bundle: koBundle, locale: enLocale, Int64(1)), "항목 1개")
        try equal(
            PLL10n.format("notice.savedMore", fallback: "%1$@ and %2$lld others", bundle: koBundle, locale: enLocale, "photo.jpg", Int64(1)),
            "photo.jpg 외 1개"
        )

        // 5. Bundle-less English fallbacks for library errors (no raw keys, no commas in status codes)
        try equal(EnrollmentError.expired.errorDescription, "Approval timed out.")
        try equal(EnrollmentError.keychain(-25300).errorDescription, "Keychain error (-25300).")
        try equal(EnrollmentError.http(503).errorDescription, "Server request failed (HTTP 503).")
        try equal(RelayError.http(429).errorDescription, "Microsoft's connection service is temporarily limiting requests. Try again shortly.")
        try equal(RelayError.http(502).errorDescription, "Microsoft's connection service returned an error (code 502).")
        try equal(NanoError.channelValidation(availability: 4, version: 1).errorDescription, "Your phone could not verify this Mac as a trusted device.")
        try equal(PhoneFileError.rejected(42).errorDescription, "Your phone rejected the file request (42).")
    }

    func testMessageBodyPlaceholdersAndLegacyCache() throws {
        // Explicit placeholder survives Codable round-trip and markThreadRead
        let mms = PhoneMessage(
            id: 10, threadId: 1, address: "+821012345678", body: "",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            isOutgoing: false, isRead: false, isMMS: true,
            attachments: ["image/jpeg"], bodyPlaceholder: .multimediaMessage
        )
        let encoded = try JSONEncoder().encode(mms)
        let decoded = try JSONDecoder().decode(PhoneMessage.self, from: encoded)
        try equal(decoded.body, "")
        try equal(decoded.bodyPlaceholder, .multimediaMessage)
        try equal(decoded.resolvedBodyPlaceholder, .multimediaMessage)

        var state = MessagingState()
        state.messages[mms.id] = mms
        try equal(state.markThreadRead(1), true)
        let updated = try unwrap(state.messages[mms.id])
        try equal(updated.isRead, true)
        try equal(updated.bodyPlaceholder, .multimediaMessage)

        // Legacy cached MMS with attachment and Korean placeholder resolves cleanly
        let legacyMMSJSON = Data(#"""
        {
          "id": {"value": 11, "isMMS": true, "isRCS": false},
          "threadId": 1,
          "address": "+821012345678",
          "body": "멀티미디어 메시지",
          "date": 700000000,
          "isOutgoing": false,
          "isRead": true,
          "isRCS": false,
          "attachments": ["image/png"],
          "mediaAttachments": []
        }
        """#.utf8)
        let legacyMMS = try JSONDecoder().decode(PhoneMessage.self, from: legacyMMSJSON)
        try equal(legacyMMS.bodyPlaceholder, .multimediaMessage)
        try equal(legacyMMS.resolvedBodyPlaceholder, .multimediaMessage)

        // Legacy cached RCS with attachment and Korean placeholder resolves cleanly
        let legacyRCSJSON = Data(#"""
        {
          "id": {"value": 12, "isMMS": false, "isRCS": true},
          "threadId": 1,
          "address": "+821012345678",
          "body": "RCS 첨부 파일",
          "date": 700000000,
          "isOutgoing": false,
          "isRead": true,
          "isRCS": true,
          "attachments": ["image/jpeg"],
          "mediaAttachments": []
        }
        """#.utf8)
        let legacyRCS = try JSONDecoder().decode(PhoneMessage.self, from: legacyRCSJSON)
        try equal(legacyRCS.bodyPlaceholder, .rcsAttachment)
        try equal(legacyRCS.resolvedBodyPlaceholder, .rcsAttachment)

        // New MMS with attachment where user literally sent "멀티미디어 메시지" stays real text (.none)
        let literalMMS = PhoneMessage(
            id: 14, threadId: 1, address: "+821012345678", body: "멀티미디어 메시지",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            isOutgoing: false, isRead: true, isMMS: true,
            attachments: ["image/jpeg"], bodyPlaceholder: .none
        )
        let roundTrippedLiteralMMS = try JSONDecoder().decode(PhoneMessage.self, from: JSONEncoder().encode(literalMMS))
        try equal(roundTrippedLiteralMMS.body, "멀티미디어 메시지")
        try equal(roundTrippedLiteralMMS.bodyPlaceholder, .none)
        try equal(roundTrippedLiteralMMS.resolvedBodyPlaceholder, nil)

        // Separate mmsMessages batch (no body) followed by mmsParts-only batch preserves .multimediaMessage
        var batchState = MessagingState()
        let mmsHeaderBatch = try MessagingBatch([
            "mmsMessages": .set([
                .init("messageIds", .int64s([901])),
                .init("threadIds", .int64s([50])),
                .init("dates", .int64s([1_700_000_000_000])),
                .init("subjects", .strings([""])),
                .init("messageBoxTypes", .int32s([1])),
                .init("readFlags", .bools([false]))
            ])
        ])
        try Phone.applyMessagingRows(mmsHeaderBatch, into: &batchState, advertised: [:])
        let afterHeader = try unwrap(batchState.messages[PhoneMessage.ID(value: 901, isMMS: true)])
        try equal(afterHeader.body, "")
        try equal(afterHeader.bodyPlaceholder, .multimediaMessage)

        let mmsPartsOnlyBatch = try MessagingBatch([
            "mmsParts": .set([
                .init("messageIds", .int64s([901])),
                .init("partIds", .int64s([7])),
                .init("contentTypes", .strings(["image/jpeg"])),
                .init("texts", .strings([""])),
                .init("names", .strings(["photo.jpg"])),
                .init("contentByteSizes", .int32s([4])),
                .init("contentBytes", .bytes(Data([0x01, 0x02, 0x03, 0x04])))
            ])
        ])
        try Phone.applyMessagingRows(mmsPartsOnlyBatch, into: &batchState, advertised: [:])
        let afterParts = try unwrap(batchState.messages[PhoneMessage.ID(value: 901, isMMS: true)])
        try equal(afterParts.body, "")
        try equal(afterParts.bodyPlaceholder, .multimediaMessage)
        try equal(afterParts.mediaAttachments.count, 1)

        // Actual user SMS/attachmentless message with identical literal text is NOT rewritten
        let literalSMS = PhoneMessage(
            id: 13, threadId: 1, address: "+821012345678", body: "멀티미디어 메시지",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            isOutgoing: false, isRead: true, isMMS: false, isRCS: false
        )
        try equal(literalSMS.bodyPlaceholder, .none)
        try equal(literalSMS.resolvedBodyPlaceholder, nil)
    }
}
