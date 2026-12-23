import Foundation
import XCTest
@testable import XdiveRoomKit

final class PhoneControlTests: XCTestCase {

    // MARK: - 1. LocalCommand deterministic parsing & multi-step guard

    func testLocalCommandBasicAndOpenAppParsing() {
        XCTAssertEqual(LocalCommand(utterance: "Open my Safari on my phone"), .openApp("Safari"))
        XCTAssertEqual(LocalCommand(utterance: "Open Settings"), .openApp("Settings"))
        XCTAssertEqual(LocalCommand(utterance: "Open Apple Maps"), .openApp("Apple Maps"))
        XCTAssertEqual(LocalCommand(utterance: "Hey please launch my Calculator app on this phone!"), .openApp("Calculator"))
        XCTAssertEqual(LocalCommand(utterance: "open safari"), .openApp("Safari"))
        XCTAssertEqual(LocalCommand(utterance: "Open YouTube"), .openApp("YouTube"))
        XCTAssertEqual(LocalCommand(utterance: "Open App Store"), .openApp("App Store"))

        XCTAssertEqual(LocalCommand(utterance: "scroll down"), .scrollDown)
        XCTAssertEqual(LocalCommand(utterance: "please scroll up now"), .scrollUp)
        XCTAssertEqual(LocalCommand(utterance: "go home"), .home)
        XCTAssertEqual(LocalCommand(utterance: "stop"), .stop)
        XCTAssertEqual(LocalCommand(utterance: "Hey stop stop!"), .stop)
        XCTAssertEqual(LocalCommand(utterance: "cancel that"), .stop)
    }

    func testLocalCommandRejectsMultiStepAndAmbiguousOpenUtterances() {
        let shouldDeferToModel = [
            "Open Safari and search flights",
            "Open Messages to text Mom",
            "Open Mail and send the invoice",
            "Open Spotify then play jazz",
            "Open Notes for grocery list",
            "Open Safari type weather",
            "Open Settings tap Wi-Fi",
            "Open Safari click login",
            "Open Phone call Alex",
            "Open Maps find coffee",
            "Open Safari look at news",
            "Open Uber book a ride",
            "Open DoorDash order lunch",
            "Open Maps go home",
            "Open Super Long Four Word App",
            "Open",
            "Open the app",
            "Open on my phone",
        ]
        for utterance in shouldDeferToModel {
            XCTAssertNil(LocalCommand(utterance: utterance), "Expected nil (defer to model) for: \(utterance)")
        }
    }

    // MARK: - 2. ActionLineParser streaming actions

    func testActionLineParserStreamingActions() {
        var parser = ActionLineParser()
        var emitted: [Action] = []
        emitted += parser.feed("tap ")
        XCTAssertTrue(emitted.isEmpty)

        emitted += parser.feed("3\ntype \"hel")
        XCTAssertEqual(emitted, [.tap(element: 3)])

        emitted += parser.feed("lo\"\nopen \"Safari\"\n")
        XCTAssertEqual(emitted, [
            .tap(element: 3),
            .type(text: "hello"),
            .open(app: "Safari"),
        ])

        emitted += parser.feed("done")
        XCTAssertEqual(emitted.count, 3)

        emitted += parser.finish()
        XCTAssertEqual(emitted, [
            .tap(element: 3),
            .type(text: "hello"),
            .open(app: "Safari"),
            .done(summary: ""),
        ])
    }

    func testActionLineParserMultiActionLine() {
        var parser = ActionLineParser()
        let actions = parser.feed("tap 37, tap 40\n")
        XCTAssertEqual(actions, [.tap(element: 37), .tap(element: 40)])
    }

    // MARK: - 3. LocalPacketRoute IPv4 reflection & checksum invariance

    func testLocalPacketRouteReflectsIPv4TCPAndPreservesChecksums() throws {
        let route = LocalPacketRoute(configuration: .standard)
        let src: [UInt8] = [10, 7, 1, 1]
        let dst: [UInt8] = [10, 7, 0, 1]
        let payload = Array("ping".utf8)

        let packet = buildIPv4TCPPacket(src: src, dst: dst, srcPort: 54321, dstPort: 8200, payload: payload)
        XCTAssertEqual(ipv4HeaderChecksum(Array(packet.prefix(20))), 0, "Original IPv4 header checksum must verify to 0")
        XCTAssertEqual(tcpChecksum(packet: packet), 0, "Original TCP checksum must verify to 0")

        let reflected = try XCTUnwrap(route.reflect(packet))
        let bytes = Array(reflected)
        XCTAssertEqual(Array(bytes[12..<16]), dst)
        XCTAssertEqual(Array(bytes[16..<20]), src)
        XCTAssertEqual(Array(bytes[40...]), payload)
        XCTAssertEqual(ipv4HeaderChecksum(Array(bytes.prefix(20))), 0, "Reflected IPv4 header checksum must remain valid")
        XCTAssertEqual(tcpChecksum(packet: reflected), 0, "Reflected TCP checksum must remain valid")

        // Wrong source/destination or non-TCP/UDP protocol (ICMP = 1) must be dropped.
        var icmp = Array(packet)
        icmp[9] = 1
        XCTAssertNil(route.reflect(Data(icmp)))

        let wrongDest = buildIPv4TCPPacket(src: src, dst: [10, 7, 0, 2], srcPort: 54321, dstPort: 8200, payload: payload)
        XCTAssertNil(route.reflect(wrongDest))
    }

    // MARK: - 4. AgentLoop direct openApp & PhoneControlSession without API key

    func testAgentLoopExecutesLocalOpenAppWithoutCallingModel() async {
        let phone = RecordingPhone()
        let model = CountingModel()
        let loop = AgentLoop(
            phone: phone,
            model: model,
            config: AgentLoopConfig(outcomePause: 0.01),
            clock: FastClock()
        )

        let collected = StatusCollector()
        let collectorTask = Task {
            for await status in loop.statuses {
                await collected.append(status)
                if status.phase == .done && status.detail == "Opened Safari" {
                    break
                }
            }
        }

        await loop.handle(utterance: "Open my Safari on my phone")
        await collectorTask.value

        let actions = await phone.performedActions()
        let modelCalls = await model.callCount()
        let statuses = await collected.snapshot()

        XCTAssertEqual(actions, [.open(app: "Safari")])
        XCTAssertEqual(modelCalls, 0)
        XCTAssertTrue(statuses.contains(AgentStatus(phase: .acting, label: "Opening Safari", detail: "Open my Safari on my phone")))
        XCTAssertTrue(statuses.contains(AgentStatus(phase: .done, label: "Done", detail: "Opened Safari")))
    }

    @MainActor
    func testPhoneControlSessionRunsLocalCommandsBeforeAPIKeyAndGuidesMultiStep() async {
        let suiteName = "ai.xdive.phonecontrol.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PhoneSecretStore.inMemoryForTesting()
        let phone = RecordingPhone()

        let session = PhoneControlSession(
            secretStore: store,
            userDefaults: defaults,
            phoneFactory: { phone }
        )

        XCTAssertFalse(session.hasAPIKey)

        // Multi-step utterance without API key reports the exact helpful setup guidance.
        await session.handleUtterance("Open Safari and search flights")
        XCTAssertEqual(session.lastActionText, PhoneControlSession.missingAPIKeyMessage)
        XCTAssertEqual(session.problemText, PhoneControlSession.missingAPIKeyMessage)

        // Simple single-intent "open <app>" executes immediately via RunnerClient/PhoneControl even without an API key.
        await session.handleUtterance("Open my Safari on my phone")
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if await phone.performedActions() == [.open(app: "Safari")] { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let performed = await phone.performedActions()
        XCTAssertEqual(performed, [.open(app: "Safari")])
        await session.stopSession()
    }

    // MARK: - 5. PhoneModelProfile Codable, SecretStore, Key Redaction & Hygiene Scan

    func testPhoneModelProfileCodableRoundTripAndStarters() throws {
        XCTAssertGreaterThanOrEqual(PhoneModelProfile.starterProfiles.count, 4)

        let custom = PhoneModelProfile(
            id: "self-hosted-vl",
            displayName: "Self-Hosted Vision",
            endpointURL: "https://models.example.invalid/v1/chat/completions",
            modelID: "custom/vision-14b",
            coordinateMode: "normalized1000",
            sendsScreenshot: true,
            timeoutSeconds: 42,
            keychainKey: "custom_phone_key"
        )
        let data = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(PhoneModelProfile.self, from: data)
        XCTAssertEqual(decoded, custom)
        XCTAssertEqual(decoded.resolvedCoordinates, .normalized1000)

        let redacted = PhoneModelTester.redact("sk-secret-1234567890-abcd", in: "Rejected key sk-secret-1234567890-abcd (prefix sk-secre ... abcd)")
        XCTAssertFalse(redacted.contains("sk-secre"))
        XCTAssertFalse(redacted.contains("abcd"))
        XCTAssertTrue(redacted.contains("[key]"))
    }

    func testPhoneSecretStoreInMemoryRoundTrip() throws {
        let store = PhoneSecretStore.inMemoryForTesting()
        XCTAssertNil(store.get("api"))
        XCTAssertTrue(store.set("tok_value_123", for: "api"))
        XCTAssertEqual(store.get("api"), "tok_value_123")
        XCTAssertTrue(store.remove("api"))
        XCTAssertNil(store.get("api"))

        let keyData = Data((0..<32).map { UInt8($0) })
        let creds = RunnerCredentials(key: keyData, clientName: "xDiveTest")
        XCTAssertTrue(store.saveRunnerCredentials(creds))
        XCTAssertEqual(store.loadRunnerCredentials(), creds)
        XCTAssertTrue(store.removeRunnerCredentials())
        XCTAssertNil(store.loadRunnerCredentials())
    }

    // MARK: - 6. DeviceHub Zero-Overlay Models, RemotePairing AuthTag & TXT Codec

    func testRemotePairingAuthTagDeterministicSixByteSipHash24() {
        let irk = Data([
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
            0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        ])
        let serviceID = "12345678-1234-5678-9ABC-123456789ABC"
        let tag1 = RemotePairingAuthTag.compute(alternateIRK: irk, serviceIdentifier: serviceID)
        let tag2 = RemotePairingAuthTag.compute(alternateIRK: irk, serviceIdentifier: serviceID)

        XCTAssertEqual(tag1.count, 6)
        XCTAssertEqual(tag1, tag2)
        // Changing either IRK or service ID must change the tag.
        let otherTag = RemotePairingAuthTag.compute(
            alternateIRK: irk,
            serviceIdentifier: "87654321-1234-5678-9ABC-123456789ABC"
        )
        XCTAssertNotEqual(tag1, otherTag)
    }

    func testRemotePairingTXTCodecRoundTripAndPairableHostAdvertisement() throws {
        let entries: [RemotePairingTXTEntry] = [
            RemotePairingTXTEntry(key: .name, value: "Trillion"),
            RemotePairingTXTEntry(key: .identifier, value: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"),
            RemotePairingTXTEntry(key: .authTag, value: Data([1, 2, 3, 4, 5, 6]).base64EncodedString()),
            RemotePairingTXTEntry(key: .authTag, value: Data([6, 5, 4, 3, 2, 1]).base64EncodedString()),
            RemotePairingTXTEntry(key: .flags, value: "0"),
            RemotePairingTXTEntry(key: .version, value: "26"),
            RemotePairingTXTEntry(key: .minimumVersion, value: "8"),
        ]
        let encoded = try RemotePairingTXTCodec.encode(entries)
        let decoded = try RemotePairingTXTCodec.entries(from: encoded)
        XCTAssertEqual(decoded, entries)

        let id = UUID()
        let irk = Data((1...16).map { UInt8($0) })
        let advert = try PairableHostAdvertisement(
            identifier: id,
            alternateIRK: irk,
            displayName: "Trillion",
            model: "Mac17,7",
            listenerPort: 54321
        )
        XCTAssertEqual(advert.serviceName, id.uuidString)
        XCTAssertEqual(advert.serviceType, "_remotepairing-pairable-host._tcp.")
        let advertEntries = try RemotePairingTXTCodec.entries(from: advert.txtRecord)
        XCTAssertTrue(advertEntries.contains(RemotePairingTXTEntry(key: .model, value: "Mac17,7")))
        XCTAssertTrue(advertEntries.contains(RemotePairingTXTEntry(key: .flags, value: "1")))
        XCTAssertTrue(advertEntries.contains(RemotePairingTXTEntry(key: .version, value: "26")))
        XCTAssertTrue(advertEntries.contains(RemotePairingTXTEntry(key: .minimumVersion, value: "17")))

        // Validate remote service parsing and peer IRK matching.
        let expectedTag = RemotePairingAuthTag.compute(alternateIRK: irk, serviceIdentifier: id.uuidString)
        let remoteTXT = try RemotePairingTXTCodec.encode([
            RemotePairingTXTEntry(key: .identifier, value: id.uuidString),
            RemotePairingTXTEntry(key: .authTag, value: expectedTag.base64EncodedString()),
            RemotePairingTXTEntry(key: .flags, value: "0"),
            RemotePairingTXTEntry(key: .version, value: "26"),
            RemotePairingTXTEntry(key: .minimumVersion, value: "8"),
        ])
        let validated = try ValidatedRemotePairingService(
            serviceName: id.uuidString,
            hostName: "iphone.local.",
            port: 49152,
            txtRecord: remoteTXT
        )
        XCTAssertEqual(validated.port, 49152)
        XCTAssertTrue(validated.matches(peerAlternateIRK: irk))
        XCTAssertFalse(validated.matches(peerAlternateIRK: Data(repeating: 0xAA, count: 16)))
    }

    func testDeviceHubKnownAppsResolutionAndBundlePassThrough() {
        XCTAssertEqual(DeviceHubKnownApps.resolve("Safari"), "com.apple.mobilesafari")
        XCTAssertEqual(DeviceHubKnownApps.resolve("  safari app "), "com.apple.mobilesafari")
        XCTAssertEqual(DeviceHubKnownApps.resolve("Settings"), "com.apple.Preferences")
        XCTAssertEqual(DeviceHubKnownApps.resolve("Messages"), "com.apple.MobileSMS")
        XCTAssertEqual(DeviceHubKnownApps.resolve("Maps"), "com.apple.Maps")
        XCTAssertEqual(DeviceHubKnownApps.resolve("Apple Maps"), "com.apple.Maps")
        XCTAssertEqual(DeviceHubKnownApps.resolve("App Store"), "com.apple.AppStore")
        XCTAssertEqual(DeviceHubKnownApps.resolve("YouTube"), "com.google.ios.youtube")
        XCTAssertEqual(DeviceHubKnownApps.resolve("WhatsApp"), "net.whatsapp.WhatsApp")
        XCTAssertEqual(DeviceHubKnownApps.resolve("Trillion"), "ai.gettrillion.ios")
        XCTAssertEqual(DeviceHubKnownApps.resolve("com.example.CustomApp"), "com.example.CustomApp")
        XCTAssertEqual(DeviceHubKnownApps.resolve("ai.gettrillion.ios"), "ai.gettrillion.ios")
    }

    func testDeviceHubControllerIdentityAndTargetRecordCodableAndKeychainRoundTrip() throws {
        let identity = DeviceHubControllerIdentity.generate()
        XCTAssertTrue(identity.isValid)
        XCTAssertEqual(identity.udid.count, 40)
        XCTAssertEqual(identity.longTermSecretKey.count, 32)
        XCTAssertEqual(identity.alternateIRK.count, 16)

        let encoded = try JSONEncoder().encode(identity)
        let decoded = try JSONDecoder().decode(DeviceHubControllerIdentity.self, from: encoded)
        XCTAssertEqual(decoded, identity)

        let store = PhoneSecretStore.inMemoryForTesting()
        XCTAssertNil(store.loadDeviceHubControllerIdentity())
        XCTAssertTrue(store.saveDeviceHubControllerIdentity(identity))
        XCTAssertEqual(store.loadDeviceHubControllerIdentity(), identity)

        let record = DeviceHubTargetRecord(
            deviceID: "00008140-0011223344556677",
            accountIdentifier: "acct-1",
            peerIdentifier: UUID().uuidString,
            peerPublicKey: Data(repeating: 0x11, count: 32),
            peerAlternateIRK: Data(repeating: 0x22, count: 16),
            displayName: "Brian's iPhone",
            productType: "iPhone17,2",
            completion: .committed
        )
        XCTAssertTrue(record.isValid)
        XCTAssertTrue(store.saveDeviceHubTargetRecord(record))
        XCTAssertEqual(store.loadDeviceHubTargetRecord(), record)
        XCTAssertTrue(store.removeDeviceHubTargetRecord())
        XCTAssertNil(store.loadDeviceHubTargetRecord())
    }

    func testDeviceHubHIDKeyboardTable() {
        XCTAssertEqual(DeviceHubHIDKeyboard.keystroke(for: "a"), .init(usage: 0x04, modifiers: 0))
        XCTAssertEqual(DeviceHubHIDKeyboard.keystroke(for: "A"), .init(usage: 0x04, modifiers: 0x02))
        XCTAssertEqual(DeviceHubHIDKeyboard.keystroke(for: "0"), .init(usage: 0x27, modifiers: 0))
        XCTAssertEqual(DeviceHubHIDKeyboard.keystroke(for: "@"), .init(usage: 0x1F, modifiers: 0x02))
        XCTAssertEqual(DeviceHubHIDKeyboard.keystroke(for: "\n"), .init(usage: 0x28, modifiers: 0))
        XCTAssertEqual(DeviceHubHIDKeyboard.keystroke(for: "\u{7F}"), .init(usage: 0x2A, modifiers: 0))
    }

    func testZeroBannedVendorStringsAcrossAllXdiveRoomKitSources() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let appRoot = testFileURL
            .deletingLastPathComponent() // XdiveRoomKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
        let roomKitRoot = appRoot.appendingPathComponent("Sources/XdiveRoomKit")

        let bannedTerms: [String] = [
            ["open", "ai"].joined(),
            ["chat", "gpt"].joined(),
            ["clau", "de"].joined(),
            ["gem", "ini"].joined(),
            ["co", "dex"].joined(),
            ["sky", "dive"].joined(),
            ["coord", "inator"].joined(),
        ]

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: roomKitRoot, includingPropertiesForKeys: [.isRegularFileKey]) else {
            XCTFail("Could not enumerate \(roomKitRoot.path)")
            return
        }

        var scannedFiles = 0
        var violations: [String] = []
        while let item = enumerator.nextObject() as? URL {
            guard item.pathExtension == "swift" else { continue }
            scannedFiles += 1
            let contents = try String(contentsOf: item, encoding: .utf8)
            let lowered = contents.lowercased()
            for term in bannedTerms where lowered.contains(term) {
                violations.append("\(item.lastPathComponent) contains banned term '\(term)'")
            }
        }

        XCTAssertGreaterThan(scannedFiles, 30, "Expected to scan all XdiveRoomKit Swift sources")
        XCTAssertTrue(violations.isEmpty, "Found banned vendor strings:\n\(violations.joined(separator: "\n"))")
    }

    // MARK: - Helpers

    private func buildIPv4TCPPacket(
        src: [UInt8],
        dst: [UInt8],
        srcPort: UInt16,
        dstPort: UInt16,
        payload: [UInt8]
    ) -> Data {
        let totalLength = UInt16(20 + 20 + payload.count)
        var ip: [UInt8] = [
            0x45, 0x00,
            UInt8(totalLength >> 8), UInt8(totalLength & 0xff),
            0x12, 0x34, 0x40, 0x00,
            64, 6, 0x00, 0x00,
            src[0], src[1], src[2], src[3],
            dst[0], dst[1], dst[2], dst[3],
        ]
        let ipSum = onesComplementChecksum(ip)
        ip[10] = UInt8(ipSum >> 8)
        ip[11] = UInt8(ipSum & 0xff)

        var tcp: [UInt8] = [
            UInt8(srcPort >> 8), UInt8(srcPort & 0xff),
            UInt8(dstPort >> 8), UInt8(dstPort & 0xff),
            0x00, 0x00, 0x00, 0x01,
            0x00, 0x00, 0x00, 0x00,
            0x50, 0x18, 0x20, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ] + payload

        let tcpLen = UInt16(tcp.count)
        let pseudo: [UInt8] = src + dst + [0x00, 6, UInt8(tcpLen >> 8), UInt8(tcpLen & 0xff)]
        let tcpSum = onesComplementChecksum(pseudo + tcp)
        tcp[16] = UInt8(tcpSum >> 8)
        tcp[17] = UInt8(tcpSum & 0xff)

        return Data(ip + tcp)
    }

    private func ipv4HeaderChecksum(_ header: [UInt8]) -> UInt16 {
        onesComplementChecksum(header)
    }

    private func tcpChecksum(packet: Data) -> UInt16 {
        let bytes = Array(packet)
        let ihl = Int(bytes[0] & 0x0f) * 4
        let src = Array(bytes[12..<16])
        let dst = Array(bytes[16..<20])
        let tcp = Array(bytes[ihl...])
        let tcpLen = UInt16(tcp.count)
        let pseudo: [UInt8] = src + dst + [0x00, bytes[9], UInt8(tcpLen >> 8), UInt8(tcpLen & 0xff)]
        return onesComplementChecksum(pseudo + tcp)
    }

    private func onesComplementChecksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += (UInt32(bytes[i]) << 8) | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count {
            sum += UInt32(bytes[i]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xffff) + (sum >> 16)
        }
        return ~UInt16(sum & 0xffff)
    }
}

// MARK: - Test Doubles

private actor RecordingPhone: PhoneControl {
    private var actions: [Action] = []

    func observe(includeImage: Bool) async throws -> Observation {
        Observation(jpeg: nil, width: 390, height: 844, elements: [])
    }

    func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        actions.append(action)
    }

    func performedActions() -> [Action] {
        actions
    }
}

private actor CountingModel: ActionModel {
    nonisolated let name = "counting-stub"
    private var calls = 0

    nonisolated func actions(for request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                await self.increment()
                continuation.yield(.action(.done(summary: "stub")))
                continuation.yield(.finished(ModelTiming(firstTokenMs: 1, firstActionMs: 1, totalMs: 1)))
                continuation.finish()
            }
        }
    }

    private func increment() { calls += 1 }
    func callCount() -> Int { calls }
}

private struct FastClock: AgentClock {
    func now() -> Date { Date() }
    func sleep(seconds: TimeInterval) async throws {}
}

private actor StatusCollector {
    private var items: [AgentStatus] = []
    func append(_ status: AgentStatus) { items.append(status) }
    func snapshot() -> [AgentStatus] { items }
}
