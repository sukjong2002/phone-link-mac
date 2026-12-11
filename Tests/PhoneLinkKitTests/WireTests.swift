import Foundation
import CoreServices
import CoreGraphics
import CryptoKit
import ImageIO
import Security
import UniformTypeIdentifiers
import PLAuth
import PLFeatures
import PLWire
import PLNano
import PLRelay

private func bytes(_ hex: String) -> Data {
    let text = Array(hex.utf8)
    return Data(stride(from: 0, to: text.count, by: 2).map {
        UInt8(String(decoding: text[$0..<$0+2], as: UTF8.self), radix: 16)!
    })
}

private func fixture(_ file: String) throws -> Any {
    let url = try unwrap(Bundle.module.url(forResource: file, withExtension: "json", subdirectory: "Fixtures"))
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url))
}

@main
struct WireTests {
    static func main() async {
        let suite = Self()
        var tests: [(String, () async throws -> Void)] = [
            ("messaging batch validation and encrypted cursor commit", suite.testMessagingCommit),
            ("messaging send confirmation via messageAck and batch acks", suite.testMessagingSendConfirmations),
            ("messaging cursor check and local read marking", suite.testMessagingCursorsAndReadState),
            ("file catalog pages, restart, and thumbnail checksum", suite.testFileCatalog),
            ("download publication quarantine, collisions, and concurrent saves", suite.testFilePublicationQuarantine),
            ("download publication failures preserve files and clean partials", suite.testFilePublicationFailures),
            ("large authenticated Blob frame", suite.testBlobReceiveSize),
            ("MMS subject encodings", suite.testMMSSubjectEncodings),
            ("phone wallpapers and device info", suite.testWallpapersAndDeviceInfo),
            ("Mac wallpaper encoding and Windows wire values", suite.testMacWallpaperReply),
            ("Mac wallpaper DRM request routing", suite.testMacWallpaperDRM),
            ("phone status includes the reported network", suite.testPhoneStatus),
            ("Mac device status DRM response", suite.testRemoteDeviceStatusReply),
            ("notification snapshot and live deltas", suite.testNotificationChanges),
            ("notification failures request bounded reconnects until sync recovers", suite.testNotificationRecovery),
            ("notification reply and dismiss requests", suite.testNotificationActions),
            ("clipboard publication lifetime and lookup", suite.testClipboardPublications),
            ("clipboard reception ignores stale responses", suite.testClipboardReception),
            ("clipboard DRM replies handle status and content requests", suite.testClipboardDRMReplies),
            ("clipboard responses accept plain, HTML and image items", suite.testClipboardItems),
            ("clipboard carried across reconnects expires after two minutes", suite.testPendingClipboard),
            ("notification ValueSets", suite.testNotificationValueSetsMatchWindowsVectors),
            ("Protobuf vectors", suite.testRepresentativeProtobufVectors),
            ("DCG, SignalR and URCP", suite.testTransportMatchesReference),
            ("Dispatcher Wake distinguishes disabled phones from other HTTP failures", suite.testWakeResponse),
            ("SignalR numeric and extension values", suite.testSignalRNumericAndExtensionValues),
            ("SRTP and tampering", suite.testSrtpInteroperabilityAndTamperRejection),
            ("malformed packets", suite.testMalformedPacketsAndOverflow),
            ("certificate profile", suite.testCertificateProfile),
            ("ContextSource protection", suite.testContextSource),
            ("Keychain round trip", suite.testKeychain),
            ("PL and WEA metadata, Keychain services, and relay headers", suite.testRegistrationProfiles),
            ("PL and WEA display name sync and account recovery after authorization rejection", suite.testDeviceDisplayNameSync),
            ("device-bound metadata auth survives refresh, expiry, and incomplete verification", suite.testDirectShareAuthorization),
            ("dual registration account list groups both own identities", suite.testDualRegistrationAccountDevices),
            ("pairing carries the logical ID separately from the signing identity", suite.testPairingLogicalDeviceID),
            ("unified PL pairing handoff enrolls WEA and shares OAuth client refresh", suite.testUnifiedPairingHandoffAndSharedAuth),
            ("CrossDevice role skips Phone Link feature sync", suite.testCrossDeviceRole),
            ("STUN binding request", suite.testStunBinding),
            ("unlink confirmation compares device ids without their suffix", suite.testUnlinkConfirmation),
            ("device list retry and coalescing", suite.testDeviceListRetryAndCoalescing),
            ("authentication error diagnostics exclude response content", suite.testAuthenticationErrorDiagnostics),
            ("device list 24h cache and 429 fallback", suite.testDeviceList24HourCacheAndFallback),
            ("ValueSet extended scalar and array types", suite.testValueSetExtendedTypes),
            ("RCS batch validation and MMS/RCS attachment byte slicing", suite.testRCSAndMMSAttachments),
            ("media/v1 original photo slicing", suite.testMediaPhotoOriginalExtraction),
            ("notification schema styles, actions, and validation", suite.testNotificationExtendedSchema),
            ("phoneapps protobuf, tag 7 sync message, and encrypted store", suite.testPhoneAppsSyncAndStore),
            ("localization catalogs, code key parity, plurals, and error fallbacks", suite.testLocalizationCatalogsAndRuntime),
            ("message body placeholders and legacy cache compatibility", suite.testMessageBodyPlaceholdersAndLegacyCache)
        ]
        if CommandLine.arguments.contains("--nano-loopback") {
            tests.append(("Swift Nano with Node mock phone", suite.testNanoLoopback))
        }
        for (name, run) in tests {
            do {
                try await run()
                print("PASS " + name)
            } catch {
                FileHandle.standardError.write(Data("FAIL \(name) · \(error)\n".utf8))
                exit(1)
            }
        }
    }

    func testFilePublicationQuarantine() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let existing = directory.appendingPathComponent("original.bin")
        try Data([0x10]).write(to: existing)
        let first = try FileDownload.saveBytes(Data([0x20]), basename: "original.bin", directory: directory)
        let second = try FileDownload.saveBytes(Data([0x30]), basename: "original.bin", directory: directory)
        try equal(first.lastPathComponent, "original (1).bin")
        try equal(second.lastPathComponent, "original (2).bin")
        try equal(try Data(contentsOf: existing), Data([0x10]))
        try equal(try Data(contentsOf: first), Data([0x20]))
        try equal(try Data(contentsOf: second), Data([0x30]))
        try checkQuarantine(first)
        try checkQuarantine(second)

        let saved = try await withThrowingTaskGroup(of: URL.self) { group in
            for index in 0..<8 {
                group.addTask {
                    try FileDownload.saveBytes(Data([UInt8(index)]), basename: "concurrent.bin", directory: directory)
                }
            }
            var urls: [URL] = []
            for try await url in group { urls.append(url) }
            return urls
        }
        try equal(Set(saved).count, 8)
        try equal(Set(try saved.map { try Data(contentsOf: $0) }), Set((0..<8).map { Data([UInt8($0)]) }))
        for url in saved { try checkQuarantine(url) }
        let names = try fm.contentsOfDirectory(atPath: directory.path)
        try equal(names.count, 11)
        try equal(names.contains(where: { $0.hasSuffix(".partial") }), false)
    }

    func testFilePublicationFailures() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }

        let existing = directory.appendingPathComponent("existing.bin")
        try Data([0x10]).write(to: existing)
        let oversizedName = String(repeating: "x", count: 300)
        try throwsError(try FileDownload.saveBytes(Data([0x20]), basename: oversizedName, directory: directory)) { _ in }
        try equal(try fm.contentsOfDirectory(atPath: directory.path), ["existing.bin"])
        try equal(try Data(contentsOf: existing), Data([0x10]))

        for name in ["", ".", "..", "/", "\0"] {
            try throwsError(try FileDownload.saveBytes(Data([0x20]), basename: name, directory: directory)) { error in
                try equal(error as? WireError, .malformed)
            }
        }
        let missing = directory.appendingPathComponent("missing.partial")
        try throwsError(try FileDownload.publish(missing, basename: "unprotected.bin", directory: directory)) { _ in }
        try equal(try fm.contentsOfDirectory(atPath: directory.path), ["existing.bin"])

        let locked = directory.appendingPathComponent("locked.partial")
        try Data([0x30]).write(to: locked)
        try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
        try throwsError(try FileDownload.publish(locked, basename: "unprotected.bin", directory: directory)) { _ in }
        try equal(fm.fileExists(atPath: directory.appendingPathComponent("unprotected.bin").path), false)
        try equal(try Data(contentsOf: locked), Data([0x30]))
    }

    func testAuthenticationErrorDiagnostics() throws {
        let sensitive = "PRIVATE-FIXTURE-CONTENT"
        let cases: [([String: Any], String)] = [
            (["error": ["code": "StrongAuthUnauthorizedRequest", "message": "Bearer " + sensitive]],
             "code=StrongAuthUnauthorizedRequest"),
            (["code": "Forbidden", "message": sensitive, "statusCode": sensitive], "code=Forbidden"),
            (["errorCode": "TooManyRequests", sensitive: sensitive], "code=TooManyRequests"),
            (["error": "invalid_grant", "access_token": sensitive], "code=invalid_grant"),
            (["message": "Bearer " + sensitive], "unclassified"),
            (["error": ["code": sensitive, "message": sensitive]], "unclassified"),
            (["code": "Forbidden\n" + sensitive], "unclassified"),
            (["statusCode": ["access_token": sensitive]], "unclassified"),
            ([sensitive: sensitive], "unclassified")
        ]
        for (payload, expected) in cases {
            let data = try JSONSerialization.data(withJSONObject: payload)
            try equal(EnrollmentClient.safeErrorSummary(data), expected)
        }
        try equal(EnrollmentClient.safeErrorSummary(Data()), "empty")
        try equal(EnrollmentClient.safeErrorSummary(Data(("Bearer " + sensitive).utf8)), "unclassified")
        try equal(EnrollmentClient.safeErrorSummary(Data(("[\"" + sensitive + "\"]").utf8)), "unclassified")

        var boundary = Data(#"{"code":"Forbidden"}"#.utf8)
        boundary.append(Data(repeating: 0x20, count: 64 * 1024 - boundary.count))
        try equal(EnrollmentClient.safeErrorSummary(boundary), "code=Forbidden")
        boundary.append(0x20)
        try equal(EnrollmentClient.safeErrorSummary(boundary), "oversized")
    }

    func testNotificationRecovery() throws {
        let now = ContinuousClock.now
        let lastSuccess = Date(timeIntervalSince1970: 1000)
        let timeout = Phone.isTransportInterruption(NanoError.timedOut("DCG response"))
        let disconnected = Phone.isTransportInterruption(RelayError.disconnected)
        let rejected = Phone.isTransportInterruption(RelayError.rejected)
        try equal(timeout, true)
        try equal(disconnected, true)
        try equal(rejected, false)

        var state = NotificationSyncRecovery()
        state.recordSuccess(at: lastSuccess)
        state.recordFailure(recoverable: timeout)
        try equal(state.isDelayed, true)
        try equal(state.lastSuccess, lastSuccess)
        try equal(state.requestReconnect(at: now), false)
        state.recordFailure(recoverable: rejected)
        state.recordFailure(recoverable: timeout)
        try equal(state.requestReconnect(at: now), false)
        state.recordFailure(recoverable: disconnected)
        try equal(state.requestReconnect(at: now), true)
        try equal(state.requestReconnect(at: now), false)

        state.beginSession()
        state.recordFailure(recoverable: timeout)
        try equal(state.requestReconnect(at: now + .seconds(60)), false)
        state.recordFailure(recoverable: timeout)
        try equal(state.requestReconnect(at: now + .seconds(59)), false)
        try equal(state.requestReconnect(at: now + .seconds(60)), true)
        state.beginSession()
        state.recordFailure(recoverable: timeout)
        state.recordFailure(recoverable: timeout)
        try equal(state.requestReconnect(at: now + .seconds(179)), false)
        try equal(state.requestReconnect(at: now + .seconds(180)), true)

        state.recordSuccess(at: lastSuccess.addingTimeInterval(1))
        try equal(state.isDelayed, false)
        try equal(state.lastSuccess, lastSuccess.addingTimeInterval(1))
        state.recordFailure(recoverable: timeout)
        state.recordFailure(recoverable: timeout)
        try equal(state.requestReconnect(at: now + .seconds(181)), true)
    }

    func testWakeResponse() throws {
        let disabled = Data(#"{"error":{"code":"LTWOff","message":"Device is disabled by user fixture-phone"}}"#.utf8)
        try Relay.validateWakeResponse(status: 200, body: Data())
        try throwsError(try Relay.validateWakeResponse(status: 403, body: disabled)) { error in
            guard case RelayError.linkToWindowsDisabled = error else { throw error }
        }

        let other = Data(#"{"error":{"code":"Forbidden"}}"#.utf8)
        for (status, body) in [(403, other), (403, Data("Forbidden".utf8)), (401, disabled), (429, Data())] {
            try throwsError(try Relay.validateWakeResponse(status: status, body: body)) { error in
                guard case RelayError.http(let actual) = error else { throw error }
                try equal(actual, status)
            }
        }
    }

    func testMessagingCommit() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var enrollment = Enrollment(deviceID: "fixture-desktop", identityKey: Data(repeating: 5, count: 48),
                                    certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "fixture-phone"
        let store = try MessagingStore(enrollment: enrollment, directory: folder)
        var state = try store.load()
        var transaction = MessagingPending()
        let firstID = Int64.max - 1
        transaction.remaining = [.sms: [firstID, firstID - 1], .subscription: [99]]
        let columns: (Int64) -> [ValueEntry] = { id in
            [.init("messageIds", .int64s([id])), .init("threadIds", .int64s([7])),
             .init("dates", .int64s([1234])), .init("fromAddresses", .strings(["fixture"])),
             .init("bodies", .strings(["합성 문자"])), .init("readFlags", .bools([false]))]
        }
        let bad = columns(firstID).filter { $0.key != "bodies" } + [.init("bodies", .strings([]))]
        try throwsError(try MessagingBatch(["smsMessages": .set(bad)])) {
            try equal(String(describing: $0), "length(group: \"smsMessages\", expected: 1, actual: 0)")
        }
        let first = try MessagingBatch(["smsMessages": .set(columns(firstID)),
                                        "sequenceNumbers": .set([.init("sms", .int64(Int64.max))])])
        let second = try MessagingBatch(["smsMessages": .set(columns(firstID - 1))])
        try transaction.append(first, bytes: 50)
        try equal(transaction.finished, false)
        try equal(try store.load().current, [:])
        try equal(try store.load().messages.count, 0)
        try transaction.append(second, bytes: 50)
        try equal(transaction.finished, true)
        try Phone.applyMessagingRows(first, into: &state, advertised: [.sms: [firstID: Int64.min]])
        try Phone.applyMessagingRows(second, into: &state, advertised: [:])
        state.current = try unwrap(transaction.cursors)
        try store.save(state)
        let reopened = try store.load()
        try equal(reopened.current, [.sms: Int64.max])
        try equal(reopened.snapshot.messages.count, 2)
        try Phone.applyMessagingRows(second, into: &state, advertised: [:])
        try equal(state.messages.count, 2)
        let sealed = try unwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try equal(try Data(contentsOf: sealed).range(of: Data("합성 문자".utf8)), nil)
        enrollment.partnerID = "different-fixture-phone"
        try equal(try MessagingStore(enrollment: enrollment, directory: folder).load().messages.count, 0)
        try store.clear()
        try equal(try store.load().messages.count, 0)
    }

    func testMessagingCursorsAndReadState() throws {
        let saved: [MessagingKind: Int64] = [.sms: 10, .mms: 20, .conversation: 30, .subscription: 40]
        try equal(Phone.cursorsAreUpToDate(saved: saved, expected: [.sms: 10, .mms: 20, .conversation: 30, .subscription: 40]), true)
        try equal(Phone.cursorsAreUpToDate(saved: saved, expected: [.sms: 10, .mms: -1]), true)
        try equal(Phone.cursorsAreUpToDate(saved: saved, expected: [.sms: 11, .mms: 20]), false)
        try equal(Phone.cursorsAreUpToDate(saved: [:], expected: [.sms: 10]), false)
        try equal(Phone.cursorsAreUpToDate(saved: saved, expected: [.sms: -1]), false)

        var state = MessagingState()
        state.messages[PhoneMessage.ID(value: 1, isMMS: false)] = PhoneMessage(id: 1, threadId: 9, address: "01000000000", body: "hi", date: .now, isOutgoing: false, isRead: false)
        state.messages[PhoneMessage.ID(value: 2, isMMS: false)] = PhoneMessage(id: 2, threadId: 9, address: "01000000000", body: "ok", date: .now, isOutgoing: true, isRead: false)
        try equal(state.markThreadRead(9), true)
        try equal(state.snapshot.conversations.first?.unreadCount, 0)
        try equal(state.markThreadRead(9), false)
    }

    func testMessagingSendConfirmations() throws {
        var tracker = MessageSendTracker()
        let firstTemp = UUID().uuidString
        let secondTemp = UUID().uuidString
        let firstLocal = tracker.register(tempId: firstTemp)
        let secondLocal = tracker.register(tempId: secondTemp)
        try equal(firstLocal != secondLocal, true)

        let badAck = try tracker.applyMessageAck(["correlationVector": .string("v0"), "tempId": .string(firstTemp)])
        try equal(badAck.ack == nil, true)
        let badResult = try ValueSet.decode(badAck.response).first(where: { $0.key == "result" })?.value
        try equal(badResult, LegacyValue.int32(1))

        let goodAck = try tracker.applyMessageAck([
            "correlationVector": .string("v1"),
            "tempId": .string(firstTemp),
            "id": .string("9001")
        ])
        try equal(goodAck.ack?.tempId, firstTemp)
        try equal(goodAck.ack?.id, 9001)
        let goodResult = try ValueSet.decode(goodAck.response).first(where: { $0.key == "result" })?.value
        try equal(goodResult, LegacyValue.int32(0))

        let repeated = try tracker.applyMessageAck(["tempId": .string(firstTemp), "id": .string("9001")])
        try equal(repeated.ack == nil, true)
        try equal(try ValueSet.decode(repeated.response).first(where: { $0.key == "result" })?.value, .int32(0))
        let unrelated = try tracker.applyMessageAck(["tempId": .string("other-send"), "id": .string("9002")])
        try equal(unrelated.ack == nil, true)
        let empty = try tracker.applyMessageAck(["tempId": .string(""), "id": .string("9002")])
        try equal(try ValueSet.decode(empty.response).first(where: { $0.key == "result" })?.value, .int32(1))

        let batchConfirmed = try tracker.applyBatchAcks([
            "acks": .set([.init("ids", .int64s([firstLocal, 999999, secondLocal, secondLocal]))])
        ])
        try equal(batchConfirmed.count, 1)
        try equal(batchConfirmed[0].tempId, secondTemp)
        try equal(batchConfirmed[0].id, secondLocal)

        try equal(Phone.isUnconfirmedSend(RelayError.timedOut), true)
        try equal(Phone.isUnconfirmedSend(RelayError.disconnected), true)
        try equal(Phone.isUnconfirmedSend(RelayError.rejected), false)
    }

    func testFileCatalog() async throws {
        let fixture = CatalogFixture()
        let catalog = PhoneFileCatalog { try await fixture.request($0, timeout: $1) }
        let first = try await catalog.loadNext()
        try equal(first.files.map(\.remoteID), [1])
        try equal(first.hasMore, true)
        let restarted = try await catalog.loadNext()
        try equal(restarted.files.map(\.remoteID), [2])
        try equal(restarted.hasMore, true)
        let last = try await catalog.loadNext()
        try equal(Set(last.files.map(\.remoteID)), [2, 3])
        try equal(last.hasMore, false)
        let file = try unwrap(last.files.first { $0.remoteID == 3 })
        try equal(file.isCameraPhoto, true)
        try equal(try await catalog.thumbnail(for: file), Data([0x42]))
        let mismatched = CatalogFixture(thumbnailResponseID: Data("other-request".utf8))
        let otherCatalog = PhoneFileCatalog { try await mismatched.request($0, timeout: $1) }
        do {
            _ = try await otherCatalog.thumbnail(for: file)
            throw TestFailure(description: "Expected a mismatched thumbnail ID to be rejected")
        } catch WireError.malformed {}
    }

    func testBlobReceiveSize() throws {
        let name = String(repeating: "a", count: 70)
        let bytes = Data(repeating: 0x61, count: 1234)
        var payload = fixedBytes(UInt32(0)) + fixedBytes(UInt32(1)) + fixedBytes(UInt64(0))
        payload += fixedBytes(UInt64(bytes.count)) + fixedBytes(UInt32(name.utf8.count)) + Data(name.utf8)
        payload += fixedBytes(UInt32(bytes.count)) + fixedBytes(UInt32(0)) + fixedBytes(UInt32(bytes.count)) + bytes
        var frame = fixedBytes(UInt16(3)) + fixedBytes(UInt16(1)) + fixedBytes(UInt32(0)) + fixedBytes(UInt32(2))
        frame += fixedBytes(UInt32(payload.count)) + payload + fixedBytes(UInt16(2))
        try equal(frame.count, 1362)
        let decoded = try NanoBlob.decode(frame)
        try equal(decoded.0, 1)
        try equal(decoded.1, .chunk(name: name, size: UInt64(bytes.count), blockIndex: 0,
                                    blockSize: UInt32(bytes.count), offset: 0, transaction: 1, bytes: bytes))
        try throwsError(try NanoBlob.decode(Data(frame.dropLast()))) { try equal($0 as? WireError, .malformed) }
    }

    func testNanoLoopback() async throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("phone-link-offline/Serve-MockPhone.mjs")
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", script.path]
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        func readLine() throws -> Data {
            var line = Data()
            while let byte = try output.fileHandleForReading.read(upToCount: 1), byte != Data([10]) {
                line += byte
                guard line.count <= 4096 else { throw WireError.limitExceeded }
            }
            return line
        }
        let nano = try NanoUdpSession(setup: NanoSetup(readLine()))
        do {
            try await nano.connect()
            let request = Proto.encode([.init(1, .integer(4)), .init(2, .integer(1)),
                                         .init(3, .bytes(Data([8, 1]))),
                                         .init(4, .bytes(Data("/devicestatus".utf8)))])
            let status = try await nano.request(route: "/DeviceResourceManager", body: request, allowLateRelayResponse: false)
            let drm = try Proto.decode(status.body)
            try equal(drm.integer(2), 1)
            let response = try Proto.decode(try unwrap(drm.bytes(1)))
            try equal(response.integer(1), 1)
            let device = try Proto.decode(try unwrap(response.bytes(2)))
            try equal(device.integer(1), 74)

            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let fixture = Data(repeating: 0x51, count: 145120)
            let existing = directory.appendingPathComponent("original.bin")
            try Data([0x10]).write(to: existing)
            let download = try await nano.openNamedStreams(FileDownload.scenario)
            let original = try await FileDownload.receive(name: "original.bin", streamID: "mock-original", size: UInt64(fixture.count),
                                                          over: nano, stream: download, directory: directory)
            try equal(try Data(contentsOf: existing), Data([0x10]))
            try equal(original.lastPathComponent, "original (1).bin")
            try equal(SHA256.hash(data: try Data(contentsOf: original)), SHA256.hash(data: fixture))
            try checkQuarantine(original)
            await nano.close(download)

            let interrupted = try await nano.openNamedStreams(FileDownload.scenario)
            let pendingDownload = Task {
                try await FileDownload.receive(name: "cancelled.bin", streamID: "mock-cancel-original",
                                               size: UInt64(fixture.count), over: nano, stream: interrupted,
                                               directory: directory)
            }
            defer { pendingDownload.cancel() }
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while try !FileManager.default.contentsOfDirectory(atPath: directory.path).contains(where: { $0.hasSuffix(".partial") }) {
                guard clock.now < deadline else { throw TestFailure(description: "Expected a partial download file") }
                try await Task.sleep(for: .milliseconds(10))
            }
            pendingDownload.cancel()
            do {
                _ = try await pendingDownload.value
                throw TestFailure(description: "Expected the interrupted download to cancel")
            } catch is CancellationError {}
            await nano.close(interrupted)
            try equal(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
                      Set(["original.bin", "original (1).bin"]))

            let incomplete = try await nano.openNamedStreams(FileDownload.scenario)
            do {
                _ = try await FileDownload.receive(name: "incomplete.bin", streamID: "mock-incomplete-original",
                                                  size: UInt64(fixture.count), over: nano, stream: incomplete,
                                                  directory: directory)
                throw TestFailure(description: "Expected incomplete download after bounded retries")
            } catch PhoneFileError.incomplete {}
            await nano.close(incomplete)
            try equal(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
                      Set(["original.bin", "original (1).bin"]))

            let incoming = try await nano.openNamedStreams(FileShare.receiveScenario)
            let files = try await FileShare.receive(over: nano, stream: incoming, directory: directory)
            try equal(files.map(\.lastPathComponent), ["shared.bin"])
            try equal(try Data(contentsOf: files[0]), fixture)
            try checkQuarantine(files[0])
            await nano.close(incoming)

            let upload = directory.appendingPathComponent("upload.bin")
            try Data(repeating: 0x4f, count: 101234).write(to: upload)
            let outgoing = try await nano.openNamedStreams(FileShare.sendScenario)
            try await FileShare.send([upload], over: nano, stream: outgoing)
            await nano.close(outgoing)

            let missingReceipt = try await nano.openNamedStreams(FileShare.sendScenario)
            do {
                try await FileShare.send([upload], over: nano, stream: missingReceipt)
                throw TestFailure(description: "Expected unconfirmed delivery after the share channel closed")
            } catch PhoneFileError.deliveryUnconfirmed {}
            await nano.close(missingReceipt)

            let resumed = try await nano.request(route: "/fixture/mux-resume", body: Data(), allowLateRelayResponse: false)
            try equal(resumed.body, Data(repeating: 0x52, count: 2400))
            let large = try await nano.request(route: "/fixture/large", body: Data(), allowLateRelayResponse: false)
            try equal(large.body, Data(repeating: 0x5a, count: 191123))
            let pending = Task { try await nano.request(route: "/fixture/late-relay", body: Data()) }
            defer { pending.cancel() }
            let requestID = try unwrap(String(data: readLine(), encoding: .utf8))
            try equal(UUID(uuidString: requestID) != nil, true)
            await nano.close(allowLateRelayResponses: true)
            await nano.deliverResponse(DCGMessage(headers: ["_originalRequestId": "unrelated"], body: Data([0])))
            await nano.deliverResponse(DCGMessage(headers: ["_originalRequestId": requestID], body: Data([7])))
            try equal(try await pending.value.body, Data([7]))
            await nano.close()
            process.waitUntilExit()
            try equal(process.terminationStatus, 0)
        } catch {
            await nano.close()
            throw error
        }
    }

    func testWallpapersAndDeviceInfo() throws {
        let home = Proto.encode([.init(1, .integer(7)), .init(2, .integer(1)), .init(3, .bytes(Data([0xFF, 0xD8, 0xFF])))])
        let lock = Proto.encode([.init(1, .integer(9)), .init(2, .integer(2)), .init(3, .bytes(Data([0x89, 0x50])))])
        let empty = Proto.encode([.init(1, .integer(3)), .init(2, .integer(2))])
        let result = Phone.parseWallpapers([.init(1, .bytes(home)), .init(1, .bytes(lock)), .init(1, .bytes(empty)), .init(2, .integer(1))])
        try equal(result.status, .ok)
        try equal(result.wallpapers.map(\.kind), [.home, .lock])
        try equal(result.wallpapers.map(\.id), [7, 9])
        try equal(Phone.parseWallpapers([.init(2, .integer(2))]).status, .syncDisabled)
        try equal(Phone.parseWallpapers([.init(2, .integer(3))]).status, .needsPermission)

        let list: [[String: Any]] = [
            ["id": "own-device", "displayName": "Mac"],
            ["id": "AAAA.Prod", "displayName": "민수의 Galaxy S25+", "modelName": "SM-S936N", "manufacture": "samsung", "osVersion": "16"]
        ]
        let info = try unwrap(PartnerDeviceInfo.parse(list, partnerID: "aaaa", ownID: "own-device"))
        try equal(info.name, "민수의 Galaxy S25+")
        try equal(info.model, "SM-S936N")
        try equal(info.osVersion, "16")
        let unnamed = try unwrap(PartnerDeviceInfo.parse([["id": "aaaa", "modelName": "SM-S936N", "manufacture": "samsung"]], partnerID: "aaaa", ownID: "own"))
        try equal(unnamed.name, "Samsung SM-S936N")
        try equal(PartnerDeviceInfo.parse([["id": "x", "displayName": "Unknown"]], partnerID: "y", ownID: "z"), nil)
    }

    func testMacWallpaperReply() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let imageURL = directory.appendingPathComponent("wallpaper.jpg")
        let color = "12 34 56"
        // The response always includes one metadata entry, even when no source is available.
        try equal(MacWallpaper.reply(imageURL: nil, fillColor: nil), bytes("0a00"))
        try equal(MacWallpaper.reply(imageURL: imageURL, fillColor: color), bytes("0a0c10021a0831322033342035361001"))
        try Data("corrupt".utf8).write(to: imageURL)
        try equal(MacWallpaper.reply(imageURL: imageURL, fillColor: color), bytes("0a021001"))

        for (width, height, orientation, expectedWidth, expectedHeight) in [
            (3840, 2160, 1, 910, 512), (300, 256, 1, 300, 256), (1200, 900, 6, 384, 512)
        ] {
            let context = try unwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let destination = try unwrap(CGImageDestinationCreateWithURL(imageURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try unwrap(context.makeImage()),
                                       [kCGImagePropertyOrientation: orientation] as CFDictionary)
            try equal(CGImageDestinationFinalize(destination), true)

            let reply = try Proto.decode(MacWallpaper.reply(imageURL: imageURL, fillColor: color))
            try equal(reply.integer(2), 1)
            let metadata = try Proto.decode(unwrap(reply.bytes(1)))
            try equal(metadata.integer(1), nil)
            try equal(metadata.integer(2), 1)
            let jpeg = try unwrap(metadata.bytes(3))
            let source = try unwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
            try equal(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
            let decoded = try unwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            try equal(decoded.width, expectedWidth)
            try equal(decoded.height, expectedHeight)
        }
    }

    func testMacWallpaperDRM() async throws {
        var enrollment = Enrollment(deviceID: "own-wea", identityKey: Data(), certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "phone"
        let creds = SessionCredentials(enrollment: enrollment, msaToken: "msa", dcgToken: "dcg", profile: .crossDevice)
        let phone = try Phone(creds) { _ in }
        func request(_ path: String) -> Data {
            Proto.encode([.init(1, .integer(5)), .init(2, .integer(1)), .init(3, .bytes(bytes("0a0408071001"))),
                          .init(4, .bytes(Data(path.utf8)))])
        }
        // WALLPAPER GET with resource_path omitted and encoded as an empty string, respectively.
        for body in [request("/wallpaper"), request("/wallpaper?type=2"), bytes("08051001"), bytes("080510012200")] {
            let envelope = try Proto.decode(unwrap(try await phone.answerDeviceRequest(body)))
            try equal(envelope.integer(2), 1)
            let response = try Proto.decode(unwrap(envelope.bytes(1)))
            try equal(response.filter { $0.number == 1 }.count, 1)
            let metadata = try Proto.decode(unwrap(response.bytes(1)))
            try equal(metadata.integer(1) ?? 0, 0)
        }
        try equal(try await phone.answerDeviceRequest(request("/wallpaper-extra")), nil)
        try equal(try await phone.answerDeviceRequest(bytes("08051002")), nil)
        try equal(try await phone.answerDeviceRequest(bytes("08041001")), nil)
        try equal(try await phone.answerDeviceRequest(bytes("080510012201ff")), nil)
        await phone.close()
        try equal(try await phone.answerDeviceRequest(bytes("08051001")), nil)
    }

    func testMMSSubjectEncodings() throws {
        func wrapped(_ data: Data) -> String {
            String(String.UnicodeScalarView(data.map { Unicode.Scalar($0) }))
        }
        let korean = "안녕"
        let utf8 = wrapped(Data(korean.utf8))
        let eucKR = wrapped(bytes("bec8b3e7"))
        let wire = try ValueSet.encode([.init("subjects", .strings([utf8, eucKR, korean]))])
        try equal(try ValueSet.decode(wire), [.init("subjects", .strings([utf8, eucKR, korean]))])
        try equal(Phone.decodeMMSSubject(utf8, charset: 106), korean)
        try equal(Phone.decodeMMSSubject(eucKR, charset: 38), korean)
        try equal(Phone.decodeMMSSubject(korean, charset: 106), korean)
        try equal(Phone.decodeMMSSubject("café", charset: 106), "café")
        try equal(Phone.decodeMMSSubject(utf8, charset: 4), utf8)
    }

    func testNotificationChanges() throws {
        var notifications: [String: PhoneNotification] = [:]
        let connected = Date(timeIntervalSince1970: 20)
        let snapshot = try Phone.applyNotificationBatch([
            "notificationKeys": .strings(["initial"]),
            "notifications": .strings([#"{"key":"initial","packageName":"com.example.a","postTime":10000}"#]),
            "operations": .int32s([1])
        ], to: &notifications, liveAfter: nil)
        try equal(snapshot.snapshot.map(\.id), ["initial"])
        try equal(snapshot.failedCount, 0)
        try equal(snapshot.changes.count, 0)

        let delta: [String: LegacyValue] = [
            "notificationKeys": .strings(["cached", "initial", "live"]),
            "notifications": .strings([
                #"{"key":"cached","packageName":"com.example.a","postTime":19000}"#,
                "",
                #"{"key":"live","packageName":"com.example.b","postTime":21000}"#
            ]),
            "operations": .int32s([1, 2, 1])
        ]
        let changes = try Phone.applyNotificationBatch(delta, to: &notifications, liveAfter: connected)
        try equal(changes.failedCount, 0)
        try equal(changes.snapshot.map(\.id), ["live", "cached"])
        guard case .removed("initial")? = changes.changes.first,
              case let .posted(item)? = changes.changes.last else {
            throw TestFailure(description: "Expected one removal and one live post")
        }
        try equal(item.id, "live")
        try equal(item.packageName, "com.example.b")
        try equal(changes.changes.count, 2)
        let duplicate = try Phone.applyNotificationBatch(delta, to: &notifications, liveAfter: connected)
        guard case .removed("initial")? = duplicate.changes.first else {
            throw TestFailure(description: "Removal must reach Notification Center even when the session has no row")
        }
        try equal(duplicate.changes.count, 1)
    }

    func testPhoneStatus() throws {
        let body = Proto.encode([.init(1, .integer(49)), .init(2, .integer(1)), .init(12, .integer(0)),
                                 .init(16, .integer(3)), .init(17, .integer(1))])
        let status = try Phone.decodeStatus([.init(1, .integer(1)), .init(2, .bytes(body))])
        try equal(status.battery, 49)
        try equal(status.charging, true)
        try equal(status.wifi, false)
        try equal(status.network, .cellular)
        try equal(status.metered, true)

        let unknown = Proto.encode([.init(16, .integer(99))])
        let partial = try Phone.decodeStatus([.init(1, .integer(1)), .init(2, .bytes(unknown))])
        try equal(partial.network, nil)
        try equal(partial.metered, nil)
        try equal(partial.wifi, nil)
    }

    func testRemoteDeviceStatusReply() throws {
        let wifi = Phone.remoteDeviceStatusReply(battery: 87, charging: true, powerSave: false,
                                                 network: (true, .wifi, false))
        try equal(wifi, bytes("0a0d080112090857100160018001011001"))
        let ethernet = Phone.remoteDeviceStatusReply(battery: nil, charging: false, powerSave: true,
                                                     network: (false, .ethernet, true))
        try equal(ethernet, bytes("0a0e0801120a180160008001028801011001"))
        let unavailable = Phone.remoteDeviceStatusReply(battery: nil, charging: false, powerSave: false, network: nil)
        try equal(unavailable, bytes("0a0208021001"))
    }

    func testNotificationActions() throws {
        var notifications: [String: PhoneNotification] = [:]
        let notification = try unwrap(Phone.applyNotificationBatch([
            "notificationKeys": .strings(["fixture"]),
            "notifications": .strings([#"{"key":"fixture","packageName":"com.example.chat","postTime":10000,"importance":4,"notificationActions":[{"actionName":"읽음"},{"isActionInlineReply":true,"actionName":"답장"}]}"#]),
            "operations": .int32s([1])
        ], to: &notifications, liveAfter: nil).snapshot.first)
        try equal(notification.canReply, true)
        let reply = try Phone.notificationActionEntries(notification, reply: "합성 답장")
        let decoded = Dictionary(uniqueKeysWithValues: try ValueSet.decode(ValueSet.encode(reply)).map { ($0.key, $0.value) })
        try equal(decoded["operation"], .int32(5))
        try equal(decoded["actionIndex"], .int32(1))
        try equal(decoded["inlineReplyMessage"], .string("합성 답장"))
        try equal(decoded["isActionInlineReply"], .bool(true))
        try equal(decoded["packageName"], .string("com.example.chat"))
        try equal(decoded["importance"], .int32(4))
        let regular = Dictionary(uniqueKeysWithValues: try Phone.notificationActionEntries(notification, reply: nil, actionIndex: 0).map { ($0.key, $0.value) })
        try equal(regular["operation"], .int32(5))
        try equal(regular["actionIndex"], .int32(0))
        try equal(regular["inlineReplyMessage"], nil)
        try equal(regular["isActionInlineReply"], .bool(false))
        try equal(regular["packageName"], .string("com.example.chat"))
        try equal(regular["importance"], .int32(4))
        let dismiss = Dictionary(uniqueKeysWithValues: try Phone.notificationActionEntries(notification, reply: nil).map { ($0.key, $0.value) })
        try equal(dismiss["operation"], .int32(2))
        try equal(dismiss["actionIndex"], nil)
        try equal(dismiss["inlineReplyMessage"], nil)
        try equal(dismiss["isActionInlineReply"], nil)
    }

    func testClipboardPublications() throws {
        var publications = ClipboardPublications()
        let now = ContinuousClock.now
        func text(_ value: UInt8) -> ClipboardContent { ClipboardContent(plain: "t\(value)") }
        for index: UInt8 in 0...4 {
            publications.insert(text(index + 10), id: Data([index]), now: now + .seconds(Int(index)))
        }
        try equal(publications.content(for: Data([4]), now: now + .seconds(5)), text(14))
        try equal(publications.content(for: Data([1]), now: now + .seconds(5)), text(11))
        try equal(publications.content(for: Data([0]), now: now + .seconds(5)), nil)
        try equal(publications.content(for: Data([9]), now: now + .seconds(5)), nil)
        try equal(publications.content(for: Data([1]), now: now + .seconds(31)), nil)
        try equal(publications.content(for: Data([4]), now: now + .seconds(31)), text(14))

        // Only the newest image is kept; text entries stay.
        var images = ClipboardPublications()
        images.insert(ClipboardContent(image: Data([1])), id: Data([1]), now: now)
        images.insert(text(2), id: Data([2]), now: now)
        images.insert(ClipboardContent(image: Data([3])), id: Data([3]), now: now)
        try equal(images.content(for: Data([1]), now: now), nil)
        try equal(images.content(for: Data([2]), now: now), text(2))
        try equal(images.content(for: Data([3]), now: now), ClipboardContent(image: Data([3])))
    }

    func testClipboardReception() throws {
        var reception = ClipboardReception()
        let first = try unwrap(reception.start("first"))
        try equal(reception.start("first"), nil)
        let second = try unwrap(reception.start("second"))
        try equal(reception.isCurrent(first), false)
        reception.failed(first)
        try equal(reception.start("second"), nil)
        try equal(reception.isCurrent(second), true)
        reception.failed(second)
        let retried = try unwrap(reception.start("second"))
        try equal(reception.isCurrent(second), false)
        try equal(reception.isCurrent(retried), true)
    }

    func testClipboardDRMReplies() throws {
        let correlationID = Data("clip-corr-1".utf8)
        let statusReq = Proto.encode([.init(1, .integer(5)), .init(2, .bytes(correlationID))])
        let enabledReply = try unwrap(Phone.clipboardReply(statusReq, enabled: true) { _ in nil })
        let enabledEnvelope = try Proto.decode(enabledReply)
        try equal(enabledEnvelope.integer(2), 1)
        let enabledMessage = try Proto.decode(try unwrap(enabledEnvelope.bytes(1)))
        try equal(enabledMessage.integer(2), 8)
        try equal(enabledMessage.bytes(3), correlationID)

        let disabledReply = try unwrap(Phone.clipboardReply(statusReq, enabled: false) { _ in nil })
        let disabledMessage = try Proto.decode(try unwrap(try Proto.decode(disabledReply).bytes(1)))
        try equal(disabledMessage.integer(2), 9)
        try equal(disabledMessage.bytes(3), correlationID)

        let contentReq = Proto.encode([.init(1, .integer(1)), .init(2, .bytes(correlationID))])
        try equal(try Phone.clipboardReply(contentReq, enabled: false) { _ in ClipboardContent(plain: "text") }, nil)
        let contentReply = try unwrap(Phone.clipboardReply(contentReq, enabled: true) {
            $0 == correlationID ? ClipboardContent(plain: "hello") : nil
        })
        let contentMessage = try Proto.decode(try unwrap(try Proto.decode(contentReply).bytes(1)))
        try equal(contentMessage.integer(2), 1)
        try equal(contentMessage.bytes(3), correlationID)
        let item = try Proto.decode(try unwrap(contentMessage.bytes(1)))
        try equal(item.integer(1), 2)
        try equal(item.bytes(2), Data("hello".utf8))

        // An image reply carries one IMAGE item with the bytes in field 3, the same shape the phone
        // sends, so the Mac's own parser reads it back.
        let pixels = Data([0xFF, 0xD8, 0xFF, 0x00])
        let imageReply = try unwrap(Phone.clipboardReply(contentReq, enabled: true) { _ in
            ClipboardContent(plain: "ignored", image: pixels)
        })
        let imageMessage = try Proto.decode(try unwrap(try Proto.decode(imageReply).bytes(1)))
        try equal(imageMessage.integer(2), 1)
        try equal(imageMessage.bytes(3), correlationID)
        try equal(imageMessage.filter { $0.number == 1 }.count, 1)
        let imageItem = try Proto.decode(try unwrap(imageMessage.bytes(1)))
        try equal(imageItem.integer(1), 1)
        try equal(imageItem.bytes(3), pixels)
        try equal(imageItem.bytes(2), nil)
        try equal(ClipboardItems.content(imageMessage).content, ClipboardContent(image: pixels))
    }

    func testPendingClipboard() throws {
        let start = ContinuousClock.now
        let pending = PendingClipboard(id: "clip-1", receivedAt: start)
        try equal(pending.isFresh(at: start), true)
        try equal(pending.isFresh(at: start + PendingClipboard.lifetime), true)
        try equal(pending.isFresh(at: start + PendingClipboard.lifetime + .milliseconds(1)), false)
    }

    func testClipboardItems() throws {
        func item(_ type: UInt64, _ text: String? = nil, image: Data? = nil) -> Proto.Field {
            var fields: [Proto.Field] = [.init(1, .integer(type))]
            if let text { fields.append(.init(2, .bytes(Data(text.utf8)))) }
            if let image { fields.append(.init(3, .bytes(image))) }
            return .init(1, .bytes(Proto.encode(fields)))
        }
        let status: [Proto.Field] = [.init(2, .integer(1)), .init(3, .bytes(Data("id".utf8)))]

        let plain = ClipboardItems.content([item(2, "hello")] + status)
        try equal(plain.content, ClipboardContent(plain: "hello"))

        let html = "<p>Hi &amp; <b>bye</b></p><br><span>x&nbsp;y</span>"
        let both = ClipboardItems.content([item(3, html), item(2, "Hi & bye")] + status)
        try equal(both.content, ClipboardContent(plain: "Hi & bye", html: html))

        let htmlOnly = ClipboardItems.content([item(3, html)] + status)
        try equal(htmlOnly.content, ClipboardContent(plain: "Hi & bye\n\nx y", html: html))
        try equal(htmlOnly.summary, "type=3 text=\(html.utf8.count) image=-1")

        let pixels = Data([1, 2, 3])
        let image = ClipboardItems.content([item(1, image: pixels)] + status)
        try equal(image.content, ClipboardContent(image: pixels))
        try equal(image.summary, "type=1 text=-1 image=3")

        let imageAndText = ClipboardItems.content([item(1, image: pixels), item(2, "caption")] + status)
        try equal(imageAndText.content, ClipboardContent(plain: "caption", image: pixels))

        try equal(ClipboardItems.content([item(1, image: Data())] + status).content, nil)
        let hugeImage = Data(count: ClipboardItems.imageLimit + 1)
        try equal(ClipboardItems.content([item(1, image: hugeImage)] + status).content, nil)

        let oversized = ClipboardItems.content([item(2, String(repeating: "a", count: ClipboardItems.plainLimit + 1))] + status)
        try equal(oversized.content, nil)
        try equal(ClipboardItems.content(status).summary, "no items")
    }

    func testNotificationValueSetsMatchWindowsVectors() throws {
        let vectors = try unwrap(try fixture("notification-vectors") as? [[String: Any]])
        for vector in vectors {
            let data = bytes(try unwrap(vector["hex"] as? String))
            try equal(try ValueSet.encode(ValueSet.decode(data)), data)
        }
    }

    func testRepresentativeProtobufVectors() throws {
        let vectors = try unwrap(try fixture("wire-vectors") as? [[String: Any]])
        for vector in vectors {
            let data = bytes(try unwrap(vector["hex"] as? String))
            switch vector["case"] as? String {
            case "zero-tag": try throwsError(try Proto.decode(data)) { try equal($0 as? WireError, .malformed) }
            case "truncated-varint", "truncated-length-delimited":
                try throwsError(try Proto.decode(data)) { try equal($0 as? WireError, .truncated) }
            default: try equal(try Proto.encode(Proto.decode(data)), data)
            }
        }
    }

    func testTransportMatchesReference() throws {
        let fixture = try unwrap(try fixture("swift") as? [String: Any])
        let dcg = try unwrap(fixture["dcg"] as? [String: Any])
        let data = bytes(try unwrap(dcg["data"] as? String))
        let fields = try unwrap(dcg["headers"] as? [[String]])
        let decoded = try DCGMessage.decode(data)
        try equal(decoded.encode(headerOrder: fields.map { $0[0] }), data)
        try equal(decoded.headers["_route"], "/SessionValidation")
        let hub = bytes(try unwrap(fixture["messagePack"] as? String))
        let values = try MessagePack.hubFrames(hub)
        try equal(values.count, 1)
        try equal(values.first?.array?[3], .string("Example"))
        try equal(values.first?.hubFrame(), hub)

        let mux = bytes(try unwrap(fixture["mux"] as? String))
        try equal(try MuxMessageFrame.encode(counter: 9, transaction: 2, topic: "/offline/fixture",
                                            body: Data("PhoneLinkMac".utf8)), mux)
        guard case let .chunk(chunk) = try MuxMessageFrame.decode(mux) else {
            throw TestFailure(description: "Expected MessageChannel data")
        }
        try equal(chunk.transaction, 2)
        try equal(Data(chunk.data.dropFirst(chunk.topicLength)), Data("PhoneLinkMac".utf8))

        let urcp = try unwrap(fixture["urcp"] as? [String: Any])
        let extendedACK = try URCPHeader.decode(bytes(try unwrap(urcp["data"] as? String)))
        try equal(extendedACK.sequence, 242)
        try equal(extendedACK.length, 14)

        // S25+ data packets seen during ~1 MB Mac→phone replies. The count byte's high bit marks the
        // 4-byte field; its low seven bits are the bitmap length.
        let handshake = MuxMessageFrame.handshakeBytes
        let bitmap = { (count: Int) in bytes("bfbc") + Data(repeating: 0xff, count: count - 2) }
        let longACKs: [(Data, UInt16)] = [
            (bytes("0cc0a904640092ce29df01") + bitmap(18), 0x04a9),
            (bytes("0cc06205640095" + "01ddb501") + bitmap(21), 0x0562),
            (bytes("0cc00206640015") + bitmap(21), 0x0602),
        ]
        for (header, sequence) in longACKs {
            let parsed = try URCPHeader.decode(header + handshake)
            try equal(parsed.sequence, sequence)
            try equal(parsed.length, header.count)
            try equal(try MuxMessageFrame.decode(Data((header + handshake).dropFirst(parsed.length))), .handshake)
        }
    }

    func testSrtpInteroperabilityAndTamperRejection() throws {
        let fixture = try unwrap(try fixture("swift") as? [String: Any])
        let srtp = try unwrap(fixture["srtp"] as? [String: String])
        let protection = try NanoProtection(masterKey: bytes(srtp["key"]!), masterSalt: bytes(srtp["salt"]!))
        let packet = try protection.seal(header: bytes(srtp["header"]!), body: bytes(srtp["body"]!))
        try equal(packet, bytes(srtp["packet"]!))
        try equal(try protection.open(packet).body, bytes(srtp["body"]!))
        var damaged = packet
        damaged[damaged.count - 1] ^= 1
        try throwsError(try protection.open(damaged)) { _ in }
    }

    func testMalformedPacketsAndOverflow() throws {
        try throwsError(try Proto.decode(Data([10, 127]))) { try equal($0 as? WireError, .truncated) }
        try throwsError(try Proto.decode(Data(repeating: 0xff, count: 10))) { try equal($0 as? WireError, .malformed) }
        try throwsError(try MessagePack.decode(Data([0xdd, 0xff, 0xff, 0xff, 0xff]))) { try equal($0 as? WireError, .truncated) }
        try throwsError(try URCPHeader.decode(Data([12, 0, 1, 0, 0, 0, 0x81, 0, 0]))) { try equal($0 as? WireError, .truncated) }
    }

    func testSignalRNumericAndExtensionValues() throws {
        let one = Data([0xcb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0])
        try equal(try MessagePack.decode(one).int, 1)
        try equal(try MessagePack.decode(one).encode(), one)
        let timestamp = Data([0xd6, 0xff, 0x65, 0, 0, 0])
        try equal(try MessagePack.decode(timestamp).encode(), timestamp)
        try throwsError(try MessagePack.decode(Data(timestamp.dropLast()))) {
            try equal($0 as? WireError, .truncated)
        }
    }

    func testContextSource() throws {
        let data = try unwrap(try fixture("swift") as? [String: Any])
        let vector = try unwrap(data["context"] as? [String: String])
        let cert = try unwrap(data["certificate"] as? [String: Any])
        let id = try unwrap(UUID(uuidString: try unwrap(cert["deviceID"] as? String)))
        let body = bytes(try unwrap(vector["body"]))
        let key = bytes(try unwrap(vector["key"]))
        let expected = bytes(try unwrap(vector["data"]))
        try equal(try ContextProtection.seal(body, key: key, deviceID: id, expiresIn: 20,
                                             entropy: Data(repeating: 1, count: 6)), expected)
        try equal(try ContextProtection.open(expected, key: key), body)
    }

    func testRegistrationProfiles() async throws {
        let expected: [(RegistrationProfile, String, String, String, String, String, [String])] = [
            (.phoneLink, "PL", "8cf55838-e496-42c5-829b-f8d6945288f3", "Microsoft.YourPhone_8wekyb3d8bbwe",
             "1.26101.115.0", "dev.seokjong.PhoneLinkMac.enrollment",
             ["CLIPBOARD", "HOTSPOT", "DEVICE_STATUS", "UNLINKABLE_V1", "UNLINKABLE_V2", "REMOTE_CONTROL", "FILE_TRANSFER"]),
            (.crossDevice, "WEA", "ca3b40e4-3001-4842-8f21-49c0045404f8", "MicrosoftWindows.CrossDevice_cw5n1h2txyewy",
             "1.26101.77.0", "dev.seokjong.PhoneLinkMac.enrollment.crossdevice",
             ["DEVICE_STATUS", "UNLINKABLE_V1", "FILE_TRANSFER", "FILE_TRANSFER_ONEDRIVE",
              "FILE_TRANSFER_ONEDRIVE_WNS_PUSH", "CLIPBOARD", "REMOTE_CONTROL", "HOTSPOT"])
        ]
        try equal(await EnrollmentClient().profile, .phoneLink)
        try equal(KeychainEnrollment.account, "registration")
        var enrollment = Enrollment(deviceID: "own-profile-test", identityKey: Data(), certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "partner-profile-test"
        for (profile, clientType, clientID, appID, appVersion, service, capabilities) in expected {
            try equal(profile.clientID, clientID)
            // Inspect only the configured service, without reading or writing the production Keychain.
            try equal(KeychainEnrollment(profile: profile, useDataProtection: true).service, service)
            let metadata = profile.metadata()
            try equal(metadata.compactMapValues { $0 as? String }, [
                "displayName": "PhoneLinkMac", "clientType": clientType, "clientVersion": appVersion,
                "manufacture": "Unknown", "modelName": "Unknown", "modelVersion": "Unknown", "osName": "Windows",
                "osVersion": "10.0.26100.0"
            ])
            try equal(metadata["isEnabled"] as? Bool, true)
            try equal(metadata["capabilities"] as? [String], capabilities)
            let credentials = SessionCredentials(enrollment: enrollment, msaToken: "msa", dcgToken: "dcg", profile: profile)
            let headers = try await Relay(credentials: credentials).headers
            try equal(headers["DCG-AppId"], appID)
            try equal(headers["DCG-AppVersion"], appVersion)
            try equal(headers["DCG-LogicalDeviceId"], "own-profile-test")
            try equal(headers["DCG-PartnerId"], "partner-profile-test")
        }
    }

    func testDualRegistrationAccountDevices() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let plID = "own-pl"
        let weaID = "own-wea"
        let profiles: [(RegistrationProfile, String, String, String, String)] = [
            (.phoneLink, plID, weaID, "Microsoft.YourPhone_8wekyb3d8bbwe", "1.26101.115.0"),
            (.crossDevice, weaID, plID, "MicrosoftWindows.CrossDevice_cw5n1h2txyewy", "1.26101.77.0")
        ]
        for (profile, ownID, otherOwnID, appID, appVersion) in profiles {
            let client = EnrollmentClient(profile: profile, deviceCacheDirectory: cache) { req in
                try equal(req.value(forHTTPHeaderField: "DCG-AppId"), appID)
                try equal(req.value(forHTTPHeaderField: "DCG-AppVersion"), appVersion)
                try equal(req.value(forHTTPHeaderField: "DCG-LogicalDeviceId"), ownID)
                let body = Data(#"[{"id":"OWN-PL.Prod","clientType":"PL","name":"Example PC","distinguishedDeviceId":"example-id"},{"id":"OWN-WEA.Prod","clientType":"WEA","name":"Example Mac","distinguishedDeviceId":" "},{"id":"phone.Prod","displayName":"Galaxy S25+"}]"#.utf8)
                return (body, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            var enrollment = Enrollment(deviceID: ownID, identityKey: Data(), certificate: Data(), refreshToken: "fixture")
            enrollment.partnerID = "phone"
            let creds = SessionCredentials(enrollment: enrollment, msaToken: "msa", dcgToken: "dcg", profile: profile)
            let single = try await client.accountDevices(using: creds)
            try equal(single.summaries.filter { $0.role == "self" }.count, 1)
            // A cache created before pairing the second profile must not classify it as other.
            let dual = try await client.accountDevices(using: creds, otherOwnDeviceIDs: [otherOwnID.uppercased()])
            try equal(dual.isCached, false)
            try equal(dual.summaries.map(\.role), ["self", "self", "partner"])
            try equal(dual.summaries.map(\.registeredDisplayName), ["Example PC", "Example Mac", nil])
            try equal(dual.summaries.map(\.hasDistinguishedDeviceID), [true, false, false])
            try equal(dual.partner?.name, "Galaxy S25+")
            let cached = try await client.accountDevices(using: creds, otherOwnDeviceIDs: [otherOwnID])
            try equal(cached.isCached, true)
            try equal(cached.summaries.map(\.role), ["self", "self", "partner"])
            try equal(cached.summaries.map(\.hasDistinguishedDeviceID), [true, false, false])
        }
    }

    func testPairingLogicalDeviceID() async throws {
        let store = KeychainEnrollment(service: "dev.seokjong.PhoneLinkMac.test." + UUID().uuidString)
        defer { try? store.remove() }
        let deviceID = UUID().uuidString.lowercased()
        let partnerID = UUID().uuidString.lowercased()
        let logicalID = Data(repeating: 17, count: 32).base64EncodedString()
        let identity = P384.Signing.PrivateKey()
        let pending = Enrollment(deviceID: deviceID, identityKey: identity.rawRepresentation,
                                 certificate: try Certificate.make(deviceID, key: identity), refreshToken: "fixture",
                                 logicalDeviceID: logicalID)
        try store.save(pending)
        let client = EnrollmentClient(profile: .crossDevice, store: store) { request in
            guard let url = request.url else { throw TestFailure(description: "Missing request URL") }
            if url.host == "dcg.microsoft.com" {
                try equal(request.value(forHTTPHeaderField: "DCG-LogicalDeviceId"), logicalID)
            }
            let response: [String: Any]
            switch url.path {
            case "/consumers/oauth2/v2.0/token":
                response = ["access_token": "fixture-msa"]
            case "/Auth/GenerateNonce":
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                try equal(body?["deviceId"] as? String, deviceID)
                response = ["nonce": "fixture-nonce"]
            case "/Auth/SignIn":
                response = ["deviceId": deviceID, "accessToken": "fixture-dcg"]
            case "/DevicePairingProxy/PairingSessions":
                try equal(request.httpMethod, "POST")
                try equal(request.value(forHTTPHeaderField: "clientRegionName"), Locale.current.region?.identifier)
                response = ["pairingSessionId": "fixture-pair", "pairingLink": "https://aka.ms/fixture", "state": "PENDING_QRC_SCAN"]
            case "/DevicePairingProxy/PairingSessions/fixture-pair":
                try equal(request.httpMethod, "GET")
                response = ["state": "DEVICE_PAIRED", "partnerDcgClientId": partnerID + ".Prod", "partnerDeviceKey": "fixture-pop"]
            case "/DeviceAuthProxy/EnrollDevice":
                try equal(request.value(forHTTPHeaderField: "Dcg-Token"), "fixture-dcg")
                response = ["accountCert": "fixture-cert"]
            default:
                throw TestFailure(description: "Unexpected request path: \(url.path)")
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let credentials = try await client.pair { _ in }
        try equal(credentials.enrollment.deviceID, deviceID)
        try equal(credentials.enrollment.partnerID, partnerID)
        try equal(try store.load()?.dcgLogicalDeviceID, logicalID)
        let relay = try Relay(credentials: credentials)
        try equal(await relay.headers["DCG-LogicalDeviceId"], logicalID)
    }

    func testUnifiedPairingHandoffAndSharedAuth() async throws {
        let plStore = KeychainEnrollment(service: "dev.seokjong.PhoneLinkMac.test." + UUID().uuidString)
        let weaStore = KeychainEnrollment(service: "dev.seokjong.PhoneLinkMac.test." + UUID().uuidString)
        defer {
            try? plStore.remove()
            try? weaStore.remove()
        }
        let plDeviceID = UUID().uuidString.lowercased()
        let partnerID = UUID().uuidString.lowercased()
        let plIdentity = P384.Signing.PrivateKey()
        let pendingPL = Enrollment(deviceID: plDeviceID, identityKey: plIdentity.rawRepresentation,
                                   certificate: try Certificate.make(plDeviceID, key: plIdentity),
                                   refreshToken: "pl-refresh-1", oauthClientID: RegistrationProfile.phoneLink.clientID)
        try plStore.save(pendingPL)

        let plClient = EnrollmentClient(profile: .phoneLink, store: plStore) { request in
            let url = try unwrap(request.url)
            let response: [String: Any]
            switch url.path {
            case "/consumers/oauth2/v2.0/token":
                let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                try equal(form.contains("client_id=\(RegistrationProfile.phoneLink.clientID)"), true)
                response = ["access_token": "pl-msa-1", "refresh_token": "pl-refresh-2"]
            case "/Auth/GenerateNonce":
                response = ["nonce": "pl-nonce"]
            case "/Auth/SignIn":
                response = ["deviceId": plDeviceID, "accessToken": "pl-dcg-1"]
            case "/DevicePairingProxy/PairingSessions":
                response = ["pairingSessionId": "pair-1", "pairingLink": "https://aka.ms/pair-1", "state": "PENDING_QRC_SCAN"]
            case "/DevicePairingProxy/PairingSessions/pair-1":
                response = ["state": "DEVICE_PAIRED", "partnerDcgClientId": partnerID + ".Prod", "partnerDeviceKey": "shared-pop-key"]
            case "/DeviceAuthProxy/EnrollDevice":
                response = ["accountCert": "pl-account-cert"]
            default:
                throw TestFailure(description: "Unexpected PL request \(url.path)")
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let (plCreds, handoff) = try await plClient.pairWithHandoff { _ in }
        try equal(plCreds.enrollment.partnerID, partnerID)

        // 1. Enroll WEA directly from PL handoff (no second OAuth login or second PairingSessions QR).
        actor IDBox {
            var value = ""
            func set(_ id: String) { value = id }
        }
        let weaIDBox = IDBox()
        let weaClient = EnrollmentClient(profile: .crossDevice, store: weaStore) { request in
            let url = try unwrap(request.url)
            try equal(request.value(forHTTPHeaderField: "DCG-AppId"), RegistrationProfile.crossDevice.appID)
            try equal(request.value(forHTTPHeaderField: "DCG-AppVersion"), RegistrationProfile.crossDevice.appVersion)
            let response: [String: Any]
            switch url.path {
            case "/Auth/GenerateNonce":
                try equal(request.value(forHTTPHeaderField: "Authorization"), "Bearer pl-msa-1")
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                await weaIDBox.set(try unwrap(body?["deviceId"] as? String))
                response = ["nonce": "wea-nonce"]
            case "/Auth/CreateIdentity":
                try equal(request.value(forHTTPHeaderField: "Authorization"), "Bearer pl-msa-1")
                response = ["deviceId": await weaIDBox.value, "accessToken": "wea-dcg-1"]
            case "/DeviceAuthProxy/EnrollDevice":
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                try equal(query?.first(where: { $0.name == "pop-device-key" })?.value, "shared-pop-key")
                try equal(request.value(forHTTPHeaderField: "Dcg-Token"), "wea-dcg-1")
                response = ["accountCert": "wea-account-cert"]
            default:
                throw TestFailure(description: "Unexpected WEA handoff request \(url.path)")
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let weaCreds = try await weaClient.enroll(using: handoff)
        let weaDeviceID = weaCreds.enrollment.deviceID
        try equal(weaCreds.profile, .crossDevice)
        try equal(weaCreds.enrollment.partnerID, partnerID)
        try equal(weaCreds.enrollment.refreshToken, "pl-refresh-2")
        try equal(weaCreds.enrollment.oauthClientID, RegistrationProfile.phoneLink.clientID)

        // 2. Standalone WEA resume must refresh using PL's OAuth client_id (not WEA's).
        try await weaClient.invalidateDcgToken()
        let standaloneResume = EnrollmentClient(profile: .crossDevice, store: weaStore) { request in
            let url = try unwrap(request.url)
            let response: [String: Any]
            switch url.path {
            case "/consumers/oauth2/v2.0/token":
                let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                try equal(form.contains("client_id=\(RegistrationProfile.phoneLink.clientID)"), true)
                try equal(form.contains("refresh_token=pl-refresh-2"), true)
                response = ["access_token": "pl-msa-2", "refresh_token": "pl-refresh-3"]
            case "/Auth/GenerateNonce":
                response = ["nonce": "wea-nonce-2"]
            case "/Auth/SignIn":
                try equal(request.value(forHTTPHeaderField: "Authorization"), "Bearer pl-msa-2")
                response = ["deviceId": weaDeviceID, "accessToken": "wea-dcg-2"]
            default:
                throw TestFailure(description: "Unexpected standalone WEA resume \(url.path)")
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let resumedStandalone = try await standaloneResume.resume()
        try equal(resumedStandalone.msaToken, "pl-msa-2")
        try equal(resumedStandalone.enrollment.refreshToken, "pl-refresh-3")

        // 3. Sharing auth from PL skips duplicate OAuth token refresh and syncs rotated refreshToken.
        try await standaloneResume.invalidateDcgToken()
        var rotatedPL = plCreds.enrollment
        rotatedPL.refreshToken = "pl-refresh-4"
        let freshPL = SessionCredentials(enrollment: rotatedPL, msaToken: "pl-msa-4", dcgToken: "pl-dcg-4", profile: .phoneLink)
        let sharedResume = EnrollmentClient(profile: .crossDevice, store: weaStore) { request in
            let url = try unwrap(request.url)
            let response: [String: Any]
            switch url.path {
            case "/Auth/GenerateNonce":
                try equal(request.value(forHTTPHeaderField: "Authorization"), "Bearer pl-msa-4")
                response = ["nonce": "wea-nonce-3"]
            case "/Auth/SignIn":
                try equal(request.value(forHTTPHeaderField: "Authorization"), "Bearer pl-msa-4")
                response = ["deviceId": weaDeviceID, "accessToken": "wea-dcg-3"]
            default:
                throw TestFailure(description: "Unexpected shared WEA resume \(url.path)")
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let resumedShared = try await sharedResume.resume(sharingAuthFrom: freshPL)
        try equal(resumedShared.msaToken, "pl-msa-4")
        try equal(resumedShared.dcgToken, "wea-dcg-3")
        try equal(try weaStore.load()?.refreshToken, "pl-refresh-4")
    }

    func testCrossDeviceRole() async throws {
        var enrollment = Enrollment(deviceID: "own-wea", identityKey: Data(), certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "phone"
        let creds = SessionCredentials(enrollment: enrollment, msaToken: "msa", dcgToken: "dcg", profile: .crossDevice)
        let phone = try Phone(creds) { _ in }
        try equal(await phone.role, .crossDevice)
        await phone.setClipboardEnabled(true)
        let correlationID = Data("wea-clipboard-status".utf8)
        let clipboardStatus = Proto.encode([.init(1, .integer(5)), .init(2, .bytes(correlationID))])
        let request = Proto.encode([
            .init(1, .integer(4)), .init(2, .integer(1)),
            .init(3, .bytes(clipboardStatus)), .init(4, .bytes(Data("/clipboard".utf8)))
        ])
        let reply = try unwrap(try await phone.answerDeviceRequest(request))
        let envelope = try Proto.decode(reply)
        try equal(envelope.integer(2), 1)
        let status = try Proto.decode(try unwrap(envelope.bytes(1)))
        try equal(status.integer(2), 9)
        try equal(status.bytes(3), correlationID)
        // An unopened transport would throw if either API attempted to send its normal PL requests.
        try await phone.synchronize()
        try await phone.refreshNotifications()
        do {
            _ = try await phone.wallpapers()
            throw TestFailure(description: "CrossDevice must not request wallpapers")
        } catch RelayError.rejected { }
        await phone.close()
    }

    func testDeviceDisplayNameSync() async throws {
        for profile in [RegistrationProfile.phoneLink, .crossDevice] {
            let store = KeychainEnrollment(service: "dev.seokjong.PhoneLinkMac.test." + UUID().uuidString)
            defer { try? store.remove() }
            let deviceID = UUID().uuidString.lowercased()
            let trustKey = P384.Signing.PrivateKey().rawRepresentation.base64EncodedString()
            let fixture: [String: Any] = [
                "deviceID": deviceID, "identityKey": P384.Signing.PrivateKey().rawRepresentation.base64EncodedString(),
                "certificate": "", "refreshToken": "fixture",
                "partnerID": UUID().uuidString.lowercased(), "accountCertificate": "fixture-cert",
                "trustKey": trustKey, "dcgToken": "dcg", "syncedAppVersion": profile.appVersion,
                "dcgTokenExpiresAt": Date.now.addingTimeInterval(3600).timeIntervalSinceReferenceDate,
                "lastSetDeviceInfoAt": Date.now.timeIntervalSinceReferenceDate
            ]
            let saved = try JSONDecoder().decode(Enrollment.self, from: JSONSerialization.data(withJSONObject: fixture))
            try store.save(saved)
            let credentials = SessionCredentials(enrollment: saved, msaToken: "msa", dcgToken: "dcg", profile: profile)

            func savedFields() throws -> [String: Any] {
                let data = try JSONEncoder().encode(unwrap(store.load()))
                return try unwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }

            func client(name: String, status: Int = 200) -> EnrollmentClient {
                let transport: EnrollmentClient.HTTPTransport = { request in
                    let url = try unwrap(request.url)
                    func response(_ status: Int, _ body: Data = Data()) throws -> (Data, HTTPURLResponse) {
                        (body, try unwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
                    }
                    if url.lastPathComponent == "token" {
                        return try response(200, Data(#"{"access_token":"msa"}"#.utf8))
                    }
                    try equal(url.path, "/DeviceAuthProxy/SetDeviceInfo")
                    try equal(request.value(forHTTPHeaderField: "DCG-LogicalDeviceId"), deviceID)
                    let body = try unwrap(JSONSerialization.jsonObject(with: unwrap(request.httpBody)) as? [String: Any])
                    let metadata = try unwrap(body["metadata"] as? [String: Any])
                    try equal(metadata["displayName"] as? String, name)
                    try equal(metadata["clientType"] as? String, profile.clientType)
                    try equal(metadata["capabilities"] as? [String], profile.capabilities)
                    try equal(request.value(forHTTPHeaderField: "Dcg-Token"), "dcg")
                    let error = status == 401 ? Data(#"{"error":{"code":"StrongAuthUnauthorizedRequest","categoryCode":4}}"#.utf8) : Data()
                    return try response(status, error)
                }
                return EnrollmentClient(profile: profile, store: store, transport: transport, displayName: { name })
            }

            let customName = "작업실 Mac"
            let custom = client(name: customName)
            try equal(try await custom.syncDeviceInfoIfNeeded(refreshMetadata: false), true)
            try equal(try savedFields()["syncedDisplayName"] as? String, customName)
            try equal(try await custom.syncDeviceInfoIfNeeded(using: credentials), false)

            let defaultName = RegistrationProfile.defaultDisplayName
            do {
                _ = try await client(name: defaultName, status: 503).syncDeviceInfoIfNeeded(refreshMetadata: false)
                throw TestFailure(description: "Expected failed display name update")
            } catch EnrollmentError.http(503) {
                try equal(try savedFields()["syncedDisplayName"] as? String, nil)
            }
            let reset = client(name: defaultName)
            try equal(try await reset.syncDeviceInfoIfNeeded(using: credentials, refreshMetadata: false), true)
            try equal(try savedFields()["syncedDisplayName"] as? String, defaultName)

            do {
                _ = try await client(name: customName, status: 401).syncDeviceInfoIfNeeded(using: credentials)
                throw TestFailure(description: "Expected registration authorization rejection")
            } catch EnrollmentError.deviceInfoAuthorizationRejected {}
            let rejected = try savedFields()
            try equal(rejected["deviceInfoAuthorizationRejected"] as? Bool, true)
            try equal(rejected["dcgToken"] as? String, "dcg")
            try equal(rejected["deviceID"] as? String, saved.deviceID)
            try equal(rejected["partnerID"] as? String, saved.partnerID)
            try equal(rejected["trustKey"] as? String, trustKey)

            let reopened = EnrollmentClient(profile: profile, store: store, transport: { request in
                throw TestFailure(description: "Rejected registration made an unexpected request to \(request.url?.path ?? "")")
            })
            try equal(try await reopened.activeEnrollment()?.needsDeviceInfoReRegistration, true)
            do {
                _ = try await reopened.syncDeviceInfoIfNeeded()
                throw TestFailure(description: "Expected persisted rejection to prevent another request")
            } catch EnrollmentError.deviceInfoAuthorizationRejected {}

            let unlink = EnrollmentClient(profile: profile, store: store, transport: { request in
                let url = try unwrap(request.url)
                let body: Data
                if url.lastPathComponent == "token" {
                    body = Data(#"{"access_token":"msa"}"#.utf8)
                } else {
                    try equal(url.path, "/DeviceAuthProxy/UnlinkDevice")
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    try equal(query?.first(where: { $0.name == "device-id" })?.value, deviceID)
                    body = Data()
                }
                return (body, try unwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            })
            try await unlink.unlink()
            try equal(try store.load()?.deviceID, nil)
        }
    }

    func testDirectShareAuthorization() async throws {
        for profile in [RegistrationProfile.phoneLink, .crossDevice] {
            let store = KeychainEnrollment(service: "dev.seokjong.PhoneLinkMac.test." + UUID().uuidString)
            defer { try? store.remove() }
            let deviceID = UUID().uuidString.lowercased()
            let fixture: [String: Any] = [
                "deviceID": deviceID, "identityKey": P384.Signing.PrivateKey().rawRepresentation.base64EncodedString(),
                "certificate": "", "refreshToken": "fixture", "partnerID": UUID().uuidString.lowercased(),
                "accountCertificate": "fixture-cert", "trustKey": P384.Signing.PrivateKey().rawRepresentation.base64EncodedString()
            ]
            let saved = try JSONDecoder().decode(Enrollment.self, from: JSONSerialization.data(withJSONObject: fixture))
            try store.save(saved)
            let ordinary = SessionCredentials(enrollment: saved, msaToken: "ordinary-msa", dcgToken: "ordinary-dcg", profile: profile)
            func client(listStatus: Int = 200) -> EnrollmentClient {
                EnrollmentClient(profile: profile, store: store, transport: { request in
                    let url = try unwrap(request.url)
                    try equal(request.value(forHTTPHeaderField: "Authorization"), "Bearer bound-msa")
                    let body: [String: Any]
                    var status = 200
                    switch url.path {
                    case "/Auth/GenerateNonce": body = ["nonce": "fixture-nonce"]
                    case "/Auth/SignIn": body = ["deviceId": deviceID, "accessToken": "bound-dcg"]
                    case "/DeviceAuthProxy/SetDeviceInfo":
                        try equal(request.value(forHTTPHeaderField: "Dcg-Token"), "bound-dcg")
                        body = [:]
                    case "/DeviceAuthProxy/GetDeviceInfoList":
                        status = listStatus
                        let entries: [[String: Any]] = [["id": deviceID + "." + profile.clientType,
                                                        "osName": "Windows", "distinguishedDeviceId": "fixture-device-id"]]
                        return (try JSONSerialization.data(withJSONObject: entries),
                                try unwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
                    default: throw TestFailure(description: "Unexpected metadata request \(url.path)")
                    }
                    return (try JSONSerialization.data(withJSONObject: body),
                            try unwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
                })
            }
            let expiresAt = Date.now.addingTimeInterval(3600)
            do {
                try await client(listStatus: 503).authorizeDirectShare(msaToken: "bound-msa", expiresAt: expiresAt)
                throw TestFailure(description: "Expected verification failure")
            } catch EnrollmentError.http(503) {}
            // A write that reached the server must retain its auth mode even when verification fails.
            try await client().updateDeviceInfo(using: ordinary)
            try await client().authorizeDirectShare(msaToken: "bound-msa", expiresAt: expiresAt)
            try await client().updateDeviceInfo(using: ordinary)
            var fields = try unwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(unwrap(store.load()))) as? [String: Any])
            let authorization = try unwrap(fields["deviceInfoAuthorization"] as? [String: Any])
            try equal(authorization["token"] as? String, "bound-msa")
            try equal(fields["deviceInfoAuthorizationRejected"] as? Bool, false)
            fields["deviceInfoAuthorization"] = ["token": "bound-msa", "expiresAt": Date.now.addingTimeInterval(-1).timeIntervalSinceReferenceDate]
            try store.save(JSONDecoder().decode(Enrollment.self, from: JSONSerialization.data(withJSONObject: fields)))
            let expired = EnrollmentClient(profile: profile, store: store, transport: { _ in
                throw TestFailure(description: "Expired device auth attempted a metadata request")
            })
            do {
                try await expired.updateDeviceInfo(using: ordinary)
                throw TestFailure(description: "Expected expired device auth to block the write")
            } catch EnrollmentError.deviceInfoAuthorizationExpired {}
            try equal(try await expired.activeEnrollment()?.needsDeviceInfoReRegistration, false)
        }
    }

    func testKeychain() async throws {
        let service = "dev.seokjong.PhoneLinkMac.test." + UUID().uuidString
        let store = KeychainEnrollment(service: service)
        defer { try? store.remove() }
        try equal(try store.load()?.deviceID, nil)
        let key = P384.Signing.PrivateKey()
        let id = UUID().uuidString.lowercased()
        var enrollment = Enrollment(deviceID: id, identityKey: key.rawRepresentation,
                                    certificate: try Certificate.make(id, key: key), refreshToken: "fixture-1")
        try store.save(enrollment)
        try equal(try store.load()?.deviceID, id)
        enrollment.refreshToken = "fixture-2"
        enrollment.partnerID = UUID().uuidString.lowercased()
        var fixture = try unwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(enrollment)) as? [String: Any])
        fixture["accountCertificate"] = "fixture-cert"
        enrollment = try JSONDecoder().decode(Enrollment.self, from: JSONSerialization.data(withJSONObject: fixture))
        try store.save(enrollment)
        try equal(try store.load()?.refreshToken, "fixture-2")
        let client = EnrollmentClient(store: store)
        try equal(try await client.hasActiveEnrollment(), true)
        try store.remove()
        try equal(try store.load()?.deviceID, nil)
        try equal(try await client.hasActiveEnrollment(), true)
    }

    func testCertificateProfile() throws {
        let fixture = try unwrap(try fixture("swift") as? [String: Any])
        let cert = try unwrap(fixture["certificate"] as? [String: Any])
        let id = try unwrap(cert["deviceID"] as? String)
        let time = try unwrap(cert["instant"] as? Double)
        let now = Date(timeIntervalSince1970: time / 1000)
        let key = try P384.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 47) + Data([1]))
        let serial = bytes(try unwrap(cert["serial"] as? String))
        try equal(Certificate.tbs(id, key: key.publicKey, now: now, serial: serial), bytes(cert["tbs"] as! String))
        let der = try Certificate.make(id, key: key, now: now)
        let value = try unwrap(SecCertificateCreateWithData(nil, der as CFData))
        var commonName: CFString?
        try equal(SecCertificateCopyCommonName(value, &commonName), errSecSuccess)
        try equal(commonName as String?, id)
    }

    func testStunBinding() throws {
        let txId = Data((0..<12).map { UInt8($0) })
        let req = StunBinding.encodeIceBindingRequest(
            localUfrag: "ufragLocal",
            remoteUfrag: "ufragRemote",
            remotePassword: "testpassword",
            candidatePriority: 2130706431,
            isControlling: true,
            tieBreaker: 0x123456789abcdef0,
            nominate: true,
            transactionId: txId
        )
        try equal(req.count >= 20, true)
    }

    func testUnlinkConfirmation() throws {
        let own = "0f0e0d0c-0000-4000-8000-000000000001"
        let phone: [String: Any] = ["id": "0f0e0d0c-0000-4000-8000-000000000002.Prod"]
        try equal(EnrollmentClient.deviceListConfirmsUnlink([phone], deviceID: own), true)
        try equal(EnrollmentClient.deviceListConfirmsUnlink([], deviceID: own), true)
        try equal(EnrollmentClient.deviceListConfirmsUnlink([phone, ["id": own]], deviceID: own), false)
        try equal(EnrollmentClient.deviceListConfirmsUnlink([phone, ["id": own.uppercased() + ".Prod"]], deviceID: own), false)
        try equal(EnrollmentClient.deviceListConfirmsUnlink([phone, ["name": "no id"]], deviceID: own), false)
        try equal(EnrollmentClient.deviceListConfirmsUnlink([phone, ["id": "  "]], deviceID: own), false)
        try equal(EnrollmentClient.deviceListConfirmsUnlink(Array(repeating: phone, count: 20), deviceID: own), false)
    }

    func testDeviceListRetryAndCoalescing() async throws {
        let cache1 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache2 = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: cache1)
            try? FileManager.default.removeItem(at: cache2)
        }
        actor Counter {
            var calls = 0
            func next() -> Int { calls += 1; return calls }
            func count() -> Int { calls }
        }
        var enrollment = Enrollment(deviceID: "own-device", identityKey: Data(repeating: 1, count: 48),
                                    certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "phone-device"
        let creds = SessionCredentials(enrollment: enrollment, msaToken: "msa", dcgToken: "dcg")
        let counter = Counter()
        let client = EnrollmentClient(deviceCacheDirectory: cache1, retryBaseDelay: .milliseconds(5)) { req in
            let n = await counter.next()
            if n < 3 {
                try await Task.sleep(for: .milliseconds(20))
                let res = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil,
                                          headerFields: ["Retry-After": "PRIVATE-FIXTURE-HEADER"])!
                return (Data(#"{"statusCode":429,"message":"Concurrency limit exceeded."}"#.utf8), res)
            }
            let body = try JSONSerialization.data(withJSONObject: [
                ["id": "own-device", "osName": "Windows", "clientType": "PL", "isEnabled": true],
                ["id": "phone-device", "displayName": "My Galaxy", "modelName": "SM-S936N"]
            ])
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (body, res)
        }
        async let first = client.accountDevices(using: creds)
        async let second = client.accountDevices(using: creds)
        let (a, b) = try await (first, second)
        try equal(a.partner?.name, "My Galaxy")
        try equal(b.partner?.name, "My Galaxy")
        try equal(await counter.count(), 3)

        let failingCounter = Counter()
        let failingClient = EnrollmentClient(deviceCacheDirectory: cache2, retryBaseDelay: .milliseconds(5)) { req in
            _ = await failingCounter.next()
            let res = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"statusCode":429,"message":"Concurrency limit exceeded."}"#.utf8), res)
        }
        do {
            _ = try await failingClient.accountDevices(using: creds)
            throw TestFailure(description: "Expected HTTP 429")
        } catch EnrollmentError.http(429) {
            try equal(await failingCounter.count(), 3)
        }
    }

    func testDeviceList24HourCacheAndFallback() async throws {
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        actor Mode {
            var calls = 0
            var failNext = false
            func record() -> Bool {
                calls += 1
                return failNext
            }
            func setFail(_ fail: Bool) { failNext = fail }
            func count() -> Int { calls }
        }
        var enrollment = Enrollment(deviceID: "own-cache-test", identityKey: Data(repeating: 2, count: 48),
                                    certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "phone-cache-test"
        let creds = SessionCredentials(enrollment: enrollment, msaToken: "msa", dcgToken: "dcg")
        let mode = Mode()
        let client = EnrollmentClient(deviceCacheDirectory: cacheDir, retryBaseDelay: .milliseconds(5)) { req in
            let shouldFail = await mode.record()
            if shouldFail {
                let res = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"statusCode":429}"#.utf8), res)
            }
            let body = try JSONSerialization.data(withJSONObject: [
                ["id": "own-cache-test", "osName": "Windows", "clientType": "PL", "isEnabled": true],
                ["id": "phone-cache-test", "displayName": "Galaxy S25+", "modelName": "SM-S936N"]
            ])
            let res = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (body, res)
        }
        let initial = try await client.accountDevices(using: creds)
        try equal(initial.isCached, false)
        try equal(initial.partner?.name, "Galaxy S25+")
        try equal(await mode.count(), 1)

        // Second call within 24 hours uses disk cache and avoids hitting the network.
        let second = try await client.accountDevices(using: creds)
        try equal(second.isCached, true)
        try equal(second.partner?.name, "Galaxy S25+")
        try equal(await mode.count(), 1)

        // Simulate an expired cache (> 24h) followed by 429: non-forceCloud falls back to cached peer.
        let cacheFiles = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        let cacheFile = try unwrap(cacheFiles.first)
        let staleList = AccountDeviceList(partner: initial.partner, summaries: initial.summaries,
                                          fetchedAt: Date.now.addingTimeInterval(-90_000), isCached: false)
        try JSONEncoder().encode(staleList).write(to: cacheFile, options: .atomic)
        await mode.setFail(true)

        let fallback = try await client.accountDevices(using: creds)
        try equal(fallback.isCached, true)
        try equal(fallback.partner?.name, "Galaxy S25+")
        try equal(await mode.count(), 4)
    }

    func testValueSetExtendedTypes() throws {
        func pair(_ key: String, _ inner: [Proto.Field]) -> Proto.Field {
            .init(1, .bytes(Proto.encode([.init(1, .bytes(Data(key.utf8))), .init(2, .bytes(Proto.encode(inner)))])))
        }
        let encoded = Proto.encode([
            pair("u8", [.init(1, .integer(1)), .init(2, .integer(250))]),
            pair("u64", [.init(1, .integer(7)), .init(8, .integer(9_000_000_000))]),
            pair("u64s", [.init(1, .integer(24)), .init(27, .bytes(Proto.varint(11) + Proto.varint(22)))]),
            pair("empty", [.init(1, .integer(35))])
        ])
        let decoded = Dictionary(uniqueKeysWithValues: try ValueSet.decode(encoded).map { ($0.key, $0.value) })
        try equal(decoded["u8"], .int32(250))
        try equal(decoded["u64"], .int64(9_000_000_000))
        try equal(decoded["u64s"], .int64s([11, 22]))
        try equal(decoded["empty"], .bytes(Data()))
    }

    func testRCSAndMMSAttachments() throws {
        var state = MessagingState()
        let mmsFields: [String: LegacyValue] = [
            "mmsMessages": .set([
                .init("messageIds", .int64s([501])),
                .init("threadIds", .int64s([10])),
                .init("dates", .int64s([1_700_000_000_000])),
                .init("subjects", .strings([""])),
                .init("messageBoxTypes", .int32s([1])),
                .init("readFlags", .bools([false]))
            ]),
            "mmsParts": .set([
                .init("messageIds", .int64s([501, 501])),
                .init("partIds", .int64s([1, 2])),
                .init("contentTypes", .strings(["text/plain", "image/jpeg"])),
                .init("texts", .strings(["사진 확인", ""])),
                .init("names", .strings(["", "pic.jpg"])),
                .init("contentByteSizes", .int32s([0, 4])),
                .init("contentBytes", .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])))
            ])
        ]
        let mmsBatch = try MessagingBatch(mmsFields)
        try Phone.applyMessagingRows(mmsBatch, into: &state, advertised: [:])
        let mms = try unwrap(state.messages[PhoneMessage.ID(value: 501, isMMS: true)])
        try equal(mms.body, "사진 확인")
        try equal(mms.mediaAttachments.count, 1)
        try equal(mms.mediaAttachments[0].data, Data([0xDE, 0xAD, 0xBE, 0xEF]))

        let rcsFields: [String: LegacyValue] = [
            "rcsConversations": .set([
                .init("threadIds", .int64s([20])),
                .init("recipientIds", .strings(["101"])),
                .init("canonicalAddresses", .set([
                    .init("ids", .int64s([101])),
                    .init("addresses", .strings(["+821012345678"]))
                ]))
            ]),
            "rcsChats": .set([
                .init("messageIds", .int64s([601])),
                .init("threadIds", .int64s([20])),
                .init("dates", .int64s([1_700_000_005_000])),
                .init("fromAddresses", .strings(["+821012345678"])),
                .init("bodyTexts", .strings(["RCS 안녕"])),
                .init("readFlags", .bytes(Data([1])))
            ]),
            "rcsFileTransfers": .set([
                .init("messageIds", .int64s([602])),
                .init("threadIds", .int64s([20])),
                .init("dates", .int64s([1_700_000_006_000])),
                .init("fromAddresses", .strings(["+821012345678"])),
                .init("contentTypes", .strings(["image/png"])),
                .init("readFlags", .bytes(Data([0]))),
                .init("fileNames", .strings(["clip.png"])),
                .init("fileSizes", .int32s([3])),
                .init("fileByteCounts", .int32s([3])),
                .init("fileBytes", .bytes(Data([1, 2, 3])))
            ])
        ]
        let rcsBatch = try MessagingBatch(rcsFields)
        try Phone.applyMessagingRows(rcsBatch, into: &state, advertised: [:])
        let rcsChat = try unwrap(state.messages[PhoneMessage.ID(value: 601, isMMS: false, isRCS: true)])
        try equal(rcsChat.body, "RCS 안녕")
        try equal(rcsChat.isRead, true)
        let rcsFile = try unwrap(state.messages[PhoneMessage.ID(value: 602, isMMS: false, isRCS: true)])
        try equal(rcsFile.mediaAttachments.first?.data, Data([1, 2, 3]))
        try equal(rcsFile.mediaAttachments.first?.isRCS, true)
        try equal(state.snapshot.conversations.first(where: { $0.id == 20 })?.addresses, ["+821012345678"])
    }

    func testMediaPhotoOriginalExtraction() throws {
        let fields: [String: LegacyValue] = [
            "mediaIds": .int64s([11, 22]),
            "mediaSizes": .int64s([2, 3]),
            "content": .bytes(Data([0xAA, 0xBB, 0x10, 0x20, 0x30]))
        ]
        try equal(Phone.extractPhotoOriginal(from: fields, mediaId: 11), Data([0xAA, 0xBB]))
        try equal(Phone.extractPhotoOriginal(from: fields, mediaId: 22), Data([0x10, 0x20, 0x30]))
        try equal(Phone.extractPhotoOriginal(from: fields, mediaId: 99), nil)
    }

    func testNotificationExtendedSchema() throws {
        var notifications: [String: PhoneNotification] = [:]
        let bigTextJson = #"{"key":"big","packageName":"com.example.mail","postTime":10000,"timestamp":50000,"appName":"메일","title":"short","subtitle":"계정1","text":"small","template":"android.app.Notification$BigTextStyle","bigTitle":"긴 제목","bigText":"긴 본문","importance":4,"notificationClass":1,"flags":8,"featureFlags":2,"notificationActions":[{"actionIndex":0,"actionName":"보관"},{"actionIndex":1,"actionName":"삭제"},{"actionIndex":2,"actionName":"읽음"},{"actionIndex":3,"actionName":"초과"},{"actionIndex":4,"actionName":"답장","isActionInlineReply":true}]}"#
        let inboxJson = #"{"key":"inbox","packageName":"com.example.news","postTime":20000,"template":"android.app.Notification$InboxStyle","textLines":["첫째 줄","둘째 줄"]}"#
        let msgJson = #"{"key":"msg","packageName":"com.example.msg","postTime":30000,"template":"android.app.Notification$MessagingStyle","senderNames":["A","B","C","D","E","F","G","H"],"messages":["1","2","3","4","5","6","7","8"]}"#
        let missingPkgJson = #"{"key":"bad","postTime":40000,"title":"missing"}"#
        let ignoredJson = "{}"

        let batch = try Phone.applyNotificationBatch([
            "notificationKeys": .strings(["big", "inbox", "msg", "bad", "ignored"]),
            "notifications": .strings([bigTextJson, inboxJson, msgJson, missingPkgJson, ignoredJson]),
            "operations": .int32s([1, 1, 3, 1, 4])
        ], to: &notifications, liveAfter: nil)

        try equal(batch.count, 5)
        try equal(batch.failedCount, 1)
        try equal(notifications["bad"], nil)
        try equal(notifications["ignored"], nil)

        let big = try unwrap(notifications["big"])
        try equal(big.title, "긴 제목")
        try equal(big.subtitle, "계정1")
        try equal(big.body, "긴 본문")
        try equal(big.posted, Date(timeIntervalSince1970: 50))
        try equal(big.importance, 4)
        try equal(big.notificationClass, 1)
        try equal(big.flags, 8)
        try equal(big.supportsLaunch, true)
        try equal(big.regularActions.map(\.name), ["보관", "삭제", "읽음"])
        try equal(big.replyActionIndex, 4)
        try equal(big.preview, big.body)

        let inbox = try unwrap(notifications["inbox"])
        try equal(inbox.body, "첫째 줄\n둘째 줄")
        try equal(inbox.preview, inbox.body)

        let msg = try unwrap(notifications["msg"])
        try equal(msg.body, "B: 2\nC: 3\nD: 4\nE: 5\nF: 6\nG: 7\nH: 8")
        try equal(msg.preview, "H: 8")

        try throwsError(try Phone.applyNotificationBatch([
            "notificationKeys": .strings(["a"]),
            "notifications": .strings([]),
            "operations": .int32s([1])
        ], to: &notifications, liveAfter: nil)) {
            try equal($0 as? WireError, .malformed)
        }
    }

    func testPhoneAppsSyncAndStore() throws {
        let continuity = try unwrap(try fixture("continuity-vectors") as? [String: Any])
        let responses = try unwrap(continuity["responses"] as? [[String: Any]])
        let phoneVector = try unwrap(responses.first { ($0["contentType"] as? String) == "phoneApps" })
        let vectorHex = try unwrap(phoneVector["hex"] as? String)
        let decodedVector = try PhoneAppsWire.decodeResponse(bytes(vectorHex))
        try equal(decodedVector.status, 1)
        try equal(decodedVector.sequence, 81)
        try equal(decodedVector.operations.count, 2)

        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let phoneApp1 = Proto.encode([
            .init(1, .integer(101)),
            .init(2, .bytes(Data("com.example.Chat".utf8))),
            .init(3, .bytes(Proto.encode([.init(1, .integer(1700000000)), .init(2, .integer(0))]))),
            .init(4, .bytes(Data("채팅".utf8))),
            .init(5, .bytes(Data("1.2.3".utf8))),
            .init(6, .integer(1)),
            .init(7, .bytes(pngHeader)),
            .init(8, .integer(555))
        ])
        let meta = Proto.encode([.init(1, .bytes(Proto.encode([
            .init(1, .bytes(Data("phoneApps".utf8))),
            .init(2, .integer(10))
        ])))])
        let initialBytes = Proto.encode([
            .init(1, .integer(1)),
            .init(2, .bytes(meta)),
            .init(3, .bytes(Proto.encode([.init(1, .bytes(Proto.encode([.init(1, .bytes(phoneApp1))])))])))
        ])
        let initialResp = try PhoneAppsWire.decodeResponse(initialBytes)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var enrollment = Enrollment(deviceID: "fixture-desktop", identityKey: Data(repeating: 9, count: 48),
                                    certificate: Data(), refreshToken: "fixture")
        enrollment.partnerID = "fixture-phone"
        let store = try PhoneAppsStore(enrollment: enrollment, directory: folder)
        var state = try store.load()
        try equal(try state.apply(initialResp), .applied(upserts: 1, deletes: 0))
        try equal(state.cursor, 10)
        try equal(state.byPackage["com.example.Chat"]?.iconData, pngHeader)
        try equal(state.byPackage["com.example.chat"], nil)

        // Status != 1 and sequence regression must leave cursor & state intact.
        try equal(try state.apply(PhoneAppsResponse(status: 5, sequence: nil, operations: [])), .nonOK(5))
        try equal(try state.apply(PhoneAppsResponse(status: 1, sequence: 9, operations: [.delete(101)])), .regression)
        try equal(try state.apply(PhoneAppsResponse(status: 1, sequence: 10, operations: [])), .unchanged)
        try equal(state.cursor, 10)
        try equal(state.records.count, 1)

        // Icon preservation when checksum matches and iconData is omitted, plus delete.
        let updatedWithoutIcon = PhoneAppInfo(id: 101, packageName: "com.example.Chat", appName: "채팅2",
                                              appVersion: "1.2.4", favoriteRank: 2, iconData: Data(), checksum: 555)
        try equal(try state.apply(PhoneAppsResponse(status: 1, sequence: 11, operations: [.upsert(updatedWithoutIcon)])),
                  .applied(upserts: 1, deletes: 0))
        try equal(state.byPackage["com.example.Chat"]?.iconData, pngHeader)
        try equal(state.byPackage["com.example.Chat"]?.appName, "채팅2")
        try store.save(state)

        let reopened = try store.load()
        try equal(reopened.cursor, 11)
        try equal(reopened.byPackage["com.example.Chat"]?.iconData, pngHeader)

        // Encrypted at rest and isolated by partner.
        let sealed = try unwrap(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try equal(try Data(contentsOf: sealed).range(of: Data("com.example.Chat".utf8)), nil)
        enrollment.partnerID = "other-phone"
        try equal(try PhoneAppsStore(enrollment: enrollment, directory: folder).load().records.count, 0)
        try store.clear()
        try equal(try store.load().records.count, 0)

        // Tag 7 ContextPublish SyncMessage decoding.
        let syncMsg = Proto.encode([.init(1, .bytes(Proto.encode([
            .init(1, .bytes(Data("phoneApps".utf8))),
            .init(2, .integer(1601))
        ])))])
        let pub = Proto.encode([
            .init(1, .integer(7)),
            .init(4, .bytes(Proto.encode([.init(2, .bytes(syncMsg))])))
        ])
        let entries = try unwrap(PhoneAppsWire.decodeSyncPublication(pub))
        try equal(entries.count, 1)
        try equal(entries[0].contentType, "phoneApps")
        try equal(entries[0].sequence, 1601)
    }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

private func checkQuarantine(_ url: URL) throws {
    let values = try (url as NSURL).resourceValues(forKeys: [.quarantinePropertiesKey])
    let quarantine = try unwrap(values[.quarantinePropertiesKey] as? [String: Any])
    try equal(quarantine[kLSQuarantineTypeKey as String] as? String, kLSQuarantineTypeOtherDownload as String)
    try equal(quarantine[kLSQuarantineAgentNameKey as String] as? String, "PhoneLinkMac")
    try equal(quarantine[kLSQuarantineTimeStampKey as String] is Date, true)
}

private func unwrap<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw TestFailure(description: "Missing fixture value at line \(line)") }
    return value
}

private func equal<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) throws {
    guard actual == expected else { throw TestFailure(description: "Fixture mismatch at line \(line)") }
}

private func throwsError<T>(_ expression: @autoclosure () throws -> T,
                            check: (Error) throws -> Void, line: UInt = #line) throws {
    do { _ = try expression() }
    catch { try check(error); return }
    throw TestFailure(description: "Expected an error at line \(line)")
}

private actor CatalogFixture {
    private var page = 0
    private let thumbnailResponseID: Data?

    init(thumbnailResponseID: Data? = nil) {
        self.thumbnailResponseID = thumbnailResponseID
    }

    func request(_ payload: Data, timeout: Int) throws -> [Proto.Field] {
        let fields = try Proto.decode(payload)
        let id = try unwrap(fields.bytes(4))
        if let request = fields.bytes(1) {
            let query = try Proto.decode(request)
            try equal(timeout, 30)
            try equal(query.integer(2), UInt64(bitPattern: Int64.min))
            try equal(query.bytes(1), Data("fixture://3".utf8))
            try equal(query.bytes(5), id)
            var response: [Proto.Field] = [
                .init(1, .integer(1)), .init(2, .bytes(Proto.encode([.init(2, .bytes(Data([0x42])))])))
            ]
            if let thumbnailResponseID { response.append(.init(5, .bytes(thumbnailResponseID))) }
            return response
        }
        try equal(timeout, 120)
        let query = try Proto.decode(try unwrap(fields.bytes(2)))
        try equal(query.integer(2), UInt64.max)
        let receivedToken = try unwrap(query.bytes(5))
        page += 1
        switch page {
        case 1:
            try equal(receivedToken, Data())
            return response(id, remoteID: 1, index: 0, next: "first")
        case 2:
            try equal(receivedToken, Data("first".utf8))
            return [.init(1, .integer(12)), .init(5, .bytes(id))]
        case 3:
            try equal(receivedToken, Data())
            return response(id, remoteID: 2, index: 0, next: "second")
        case 4:
            try equal(receivedToken, Data("second".utf8))
            return response(id, remoteID: 3, index: 1, next: nil)
        default: throw WireError.malformed
        }
    }

    private func response(_ id: Data, remoteID: UInt64, index: UInt64, next: String?) -> [Proto.Field] {
        let metadata = Proto.encode([.init(1, .integer(remoteID)), .init(2, .bytes(Data("fixture://\(remoteID)".utf8))),
            .init(3, .bytes(Data("sample.jpg".utf8))), .init(4, .bytes(Data("/DCIM/Camera/".utf8))),
            .init(6, .integer(50)), .init(9, .integer(UInt64(bitPattern: Int64.min)))])
        var batch: [Proto.Field] = [.init(1, .bytes(metadata)), .init(6, .integer(index))]
        if let next { batch += [.init(4, .integer(1)), .init(5, .bytes(Data(next.utf8)))] }
        let response = Proto.encode([.init(1, .bytes(Proto.encode(batch)))])
        return [.init(1, .integer(1)), .init(3, .bytes(response)), .init(5, .bytes(id))]
    }
}
