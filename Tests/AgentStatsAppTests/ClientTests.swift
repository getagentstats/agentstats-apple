import Foundation
import XCTest
@testable import AgentStatsApp

/// A clock the test moves by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Int64 = 1_794_136_000_000 // 2026-11-08 11:06:40 UTC, a Sunday
    var now: Int64 { lock.lock(); defer { lock.unlock() }; return t }
    func advance(minutes: Double) { lock.lock(); t += Int64(minutes * 60_000); lock.unlock() }
}

/// Records what would be sent and answers with the next scripted response (accepted when there's none).
actor TestTransport: Transport {
    var bodies: [Client.Body] = []
    var gzipped: [Bool] = []
    var responses: [SendResponse] = []

    func reply(_ r: SendResult..., config: RemoteConfig? = nil) { responses.append(contentsOf: r.map { SendResponse(result: $0, config: config) }) }

    func send(_ body: Data, gzipped: Bool) async -> SendResponse {
        self.gzipped.append(gzipped)
        let data = gzipped ? (try? Self.gunzip(body)) ?? body : body
        bodies.append(try! JSONDecoder().decode(Client.Body.self, from: data))
        return responses.isEmpty ? SendResponse(result: .accepted) : responses.removeFirst()
    }

    /// Reverses Gzip.compress: skip the 10-byte header, inflate, check the trailer.
    static func gunzip(_ data: Data) throws -> Data {
        let raw = data.subdata(in: 10..<(data.count - 8))
        let out = try (raw as NSData).decompressed(using: .zlib) as Data
        let crc = data.subdata(in: (data.count - 8)..<(data.count - 4)).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(UInt32(littleEndian: crc), Gzip.crc32(out))
        return out
    }
}

final class ClientTests: XCTestCase {
    let device = DeviceInfo(os: "iOS", osVersion: "26.1", type: "Mobile", model: "iPhone17,1", width: nil, locale: "en-US", timezone: "Europe/Amsterdam", appVersion: "2.3.0", build: "412", channel: "app_store", env: "production")
    var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("agentstats-test-\(UUID().uuidString)/queue.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    func client(_ transport: TestTransport, _ clock: TestClock, store: StateStore = MemoryStore(), file: URL? = nil, device: DeviceInfo? = nil, config: Client.Config = .init()) -> Client {
        Client(install: "install-0123456789", device: device ?? self.device, transport: transport, store: store, queueFile: file, config: config, now: { clock.now })
    }

    func events(_ transport: TestTransport) async -> [Event] { await transport.bodies.flatMap(\.events) }

    func testABatchCarriesTheProtocolV2Envelope() async {
        let transport = TestTransport()
        let c = client(transport, TestClock())
        c.setTrait("plan", "pro")
        c.setAppearance(dark: true, a11y: ["large_text"])
        c.screen("Home", props: nil)
        await c.flush()
        let body = await transport.bodies[0]
        XCTAssertEqual(body.v, 2)
        XCTAssertEqual(body.attempt, 1)
        XCTAssertEqual(body.env, "production")
        XCTAssertEqual(body.installWeek, "2026-11-02") // the Monday of the install's week
        XCTAssertEqual(body.app, .init(version: "2.3.0", build: "412", channel: "app_store"))
        XCTAssertEqual(body.device.model, "iPhone17,1")
        XCTAssertEqual(body.device.dark, true)
        XCTAssertEqual(body.device.a11y, ["large_text"])
        XCTAssertEqual(body.traits, ["plan": "pro"])
        XCTAssertGreaterThan(body.sentAt, 0)
        // The day's first event comes with an active event for the install's first day (no gap).
        XCTAssertEqual(body.events.map(\.type), ["active", "screen"])
        XCTAssertNil(body.events[0].gap)
        XCTAssertEqual(Set(body.events.map(\.id)).count, 2)
    }

    func testOneActiveEventPerDayWithTheDaysSinceTheLastOne() async {
        let transport = TestTransport()
        let clock = TestClock()
        let store = MemoryStore()
        let c = client(transport, clock, store: store)
        c.screen("Home", props: nil)
        c.screen("Settings", props: nil)
        clock.advance(minutes: 60 * 24 * 3)
        c.screen("Home", props: nil)
        await c.flush()
        let active = await events(transport).filter { $0.type == "active" }
        XCTAssertEqual(active.count, 2)
        XCTAssertNil(active[0].gap)
        XCTAssertEqual(active[1].gap, 3)
    }

    func testScreensAndEventsShareASessionAndEventsCarryTheScreenAndTimer() async {
        let transport = TestTransport()
        let clock = TestClock()
        let c = client(transport, clock)
        c.screen("Home", props: nil)
        c.startTimer("Export")
        clock.advance(minutes: 0.5)
        c.track("Export", props: ["format": "csv"], value: nil)
        c.track("Signup", props: nil, value: 42)
        await c.flush()
        let e = await events(transport).filter { $0.type != "active" }
        XCTAssertEqual(e[1].screen, "Home")
        XCTAssertEqual(e[1].value, 30)
        XCTAssertEqual(e[1].props, ["format": "csv"])
        XCTAssertEqual(e[2].value, 42)
        XCTAssertEqual(Set(e.map(\.session)).count, 1)
    }

    func testCountersAddUpOnTheDeviceAndGoOutWithTimeInTheApp() async {
        let transport = TestTransport()
        let clock = TestClock()
        let c = client(transport, clock)
        c.screen("Home", props: nil)
        for _ in 0..<37 { c.count("query.run", by: 1) }
        c.count("rows.edited", by: 5)
        clock.advance(minutes: 10)
        c.summaries() // not yet: 30 minutes
        clock.advance(minutes: 25)
        c.summaries()
        await c.flush()
        let e = await events(transport)
        XCTAssertEqual(e.filter { $0.type == "count" }.map { "\($0.name)=\($0.count ?? 0)" }, ["query.run=37", "rows.edited=5"])
        XCTAssertEqual(e.first { $0.type == "time" }?.value, 35 * 60_000)
    }

    func testANewSessionAfterThirtyMinutesIdleOrInTheBackground() async {
        let transport = TestTransport()
        let clock = TestClock()
        let c = client(transport, clock)
        c.screen("A", props: nil)
        clock.advance(minutes: 29)
        c.screen("B", props: nil)
        clock.advance(minutes: 31)
        c.screen("C", props: nil)
        c.didEnterBackground()
        clock.advance(minutes: 45)
        c.willEnterForeground()
        c.screen("D", props: nil)
        await c.flush()
        let s = await events(transport).filter { $0.type == "screen" }.map(\.session)
        XCTAssertEqual(s[0], s[1])
        XCTAssertNotEqual(s[1], s[2])
        XCTAssertNotEqual(s[2], s[3])
    }

    func testInstallUpdateAndCrashAtLaunch() async {
        let transport = TestTransport()
        let clock = TestClock()
        let store = MemoryStore()
        let first = client(transport, clock, store: store)
        first.launch(isNewInstall: true, adToken: "token-123")
        first.screen("Home", props: nil) // marks the session as running…
        // …and the app dies without going to the background. Next launch, a new version:
        var newer = device
        newer.appVersion = "2.4.0"
        let second = client(transport, clock, store: store, device: newer)
        second.launch(isNewInstall: false, adToken: nil)
        await first.flush()
        await second.flush()
        let lifecycle = await events(transport).filter { $0.type == "lifecycle" }
        XCTAssertEqual(lifecycle.map(\.name), ["install", "update", "crash"])
        XCTAssertEqual(lifecycle[0].props?["adToken"], "token-123")
        XCTAssertEqual(lifecycle[1].props, ["from": "2.3.0", "to": "2.4.0"])
        let homeSession = await events(transport).first { $0.name == "Home" }!.session
        XCTAssertEqual(lifecycle[2].session, homeSession) // the crash counts against the session that crashed
    }

    func testACleanExitIsNotACrash() async {
        let transport = TestTransport()
        let store = MemoryStore()
        let first = client(transport, TestClock(), store: store)
        first.screen("Home", props: nil)
        first.cleanExit()
        let second = client(transport, TestClock(), store: store)
        second.launch(isNewInstall: false, adToken: nil)
        await second.flush()
        let crashes = await events(transport).filter { $0.name == "crash" }
        XCTAssertTrue(crashes.isEmpty)
    }

    func testRetriesKeepIdsAndCountAttempts() async {
        let transport = TestTransport()
        let clock = TestClock()
        let c = client(transport, clock)
        await transport.reply(.retry(after: 30), .rejected(400))
        c.screen("Home", props: nil)
        await c.flush()
        XCTAssertEqual(c.queuedCount, 2)
        await c.flush()
        let tries = await transport.bodies.count
        XCTAssertEqual(tries, 1) // waiting: no second try yet
        clock.advance(minutes: 1)
        await c.flush()
        let bodies = await transport.bodies
        XCTAssertEqual(bodies.map(\.attempt), [1, 2])
        XCTAssertEqual(bodies[0].events.map(\.id), bodies[1].events.map(\.id))
        XCTAssertEqual(c.queuedCount, 0) // refused: dropped
    }

    func testSplitsBatchesBySizeAndGzipsBigBodies() async {
        let transport = TestTransport()
        var config = Client.Config()
        config.flushAt = 10_000
        config.maxBatchBytes = 20_000
        let c = client(transport, TestClock(), config: config)
        for i in 0..<60 { c.track("e\(i)", props: ["text": .string(String(repeating: "x", count: 1000))], value: nil) }
        await c.flush()
        let bodies = await transport.bodies
        XCTAssertGreaterThan(bodies.count, 3)
        XCTAssertEqual(bodies.flatMap(\.events).count, 61)
        let gz = await transport.gzipped
        XCTAssertTrue(gz.allSatisfy { $0 })
    }

    func testTheDashboardCanStopRecordingAndBlockEvents() async {
        let transport = TestTransport()
        let c = client(transport, TestClock())
        await transport.reply(.accepted, config: RemoteConfig(enabled: true, flushInterval: 60, blocked: ["debug.*"]))
        c.screen("Home", props: nil)
        await c.flush()
        c.track("debug.tap", props: nil, value: nil)
        c.count("debug.count", by: 3)
        XCTAssertEqual(c.queuedCount, 0)
        c.apply(RemoteConfig(enabled: false))
        c.screen("Home", props: nil)
        XCTAssertEqual(c.queuedCount, 0)
    }

    func testBeforeSendCanChangeOrDropEvents() async {
        let transport = TestTransport()
        var config = Client.Config()
        config.beforeSend = { draft in
            if draft.name == "Secret" { return nil }
            var d = draft
            d.props = (d.props ?? [:]).filter { $0.key != "email" }
            return d
        }
        let c = client(transport, TestClock(), config: config)
        c.track("Secret", props: nil, value: nil)
        c.track("Signup", props: ["email": "a@b.c", "plan": "pro"], value: nil)
        await c.flush()
        let goals = await events(transport).filter { $0.type == "event" }
        XCTAssertEqual(goals.map(\.name), ["Signup"])
        XCTAssertEqual(goals[0].props, ["plan": "pro"])
    }

    func testErrorsKeepMessagesOnlyWhenAsked() async {
        let transport = TestTransport()
        let c = client(transport, TestClock())
        c.error(name: "NSURLErrorDomain -1009", message: "offline", props: nil)
        var config = Client.Config()
        config.captureErrorMessages = true
        let withMessages = client(transport, TestClock(), config: config)
        withMessages.error(name: "ExportError", message: "Disk full", props: nil)
        await c.flush()
        await withMessages.flush()
        let errors = await events(transport).filter { $0.type == "error" }
        XCTAssertNil(errors[0].props)
        XCTAssertEqual(errors[1].props, ["message": "Disk full"])
    }

    func testTheQueueSurvivesARelaunch() async {
        let transport = TestTransport()
        let clock = TestClock()
        await transport.reply(.retry(after: nil))
        let first = client(transport, clock, file: file)
        first.screen("Home", props: nil)
        await first.flush()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let second = client(transport, clock, file: file)
        XCTAssertEqual(second.queuedCount, 2)
        clock.advance(minutes: 1)
        await second.flush()
        let last = await transport.bodies.last!
        XCTAssertEqual(last.attempt, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testOptingOutAndReset() async {
        let transport = TestTransport()
        let store = MemoryStore()
        let c = client(transport, TestClock(), store: store, file: file)
        c.setTrait("plan", "pro")
        c.screen("Home", props: nil)
        c.setEnabled(false)
        c.track("Signup", props: nil, value: nil)
        XCTAssertEqual(c.queuedCount, 0)
        c.setEnabled(true)
        let id = c.reset()
        XCTAssertNotEqual(id, "install-0123456789")
        XCTAssertEqual(store.string("agentstats.install"), id)
        XCTAssertTrue(c.currentTraits.isEmpty)
    }

    func testGzipMatchesTheFormat() throws {
        let data = Data(String(repeating: "agentstats ", count: 500).utf8)
        let gz = try XCTUnwrap(Gzip.compress(data))
        XCTAssertEqual(Array(gz.prefix(2)), [0x1f, 0x8b])
        XCTAssertLessThan(gz.count, data.count / 5)
        XCTAssertEqual(try TestTransport.gunzip(gz), data)
        XCTAssertEqual(Gzip.crc32(Data("123456789".utf8)), 0xCBF4_3926)
    }

    func testDays() {
        XCTAssertEqual(Days.of(1_794_136_000_000), "2026-11-08")
        XCTAssertEqual(Days.monday(1_794_136_000_000), "2026-11-02")
        XCTAssertEqual(Days.between("2026-10-30", "2026-11-02"), 3)
    }

    func testDescribesThisMac() {
        let d = Platform.device()
        #if os(macOS)
        XCTAssertEqual(d.os, "macOS")
        XCTAssertEqual(d.type, "Desktop")
        XCTAssertTrue(d.model?.hasPrefix("Mac") == true || d.model?.contains("arm64") == true || d.model?.isEmpty == false)
        #endif
        XCTAssertEqual(d.env, "development") // tests build in debug
        XCTAssertNotNil(Platform.processStart())
    }

    func testCleansProperties() {
        var many: [String: PropValue] = [:]
        for i in 0..<40 { many["k\(i)"] = .int(i) }
        XCTAssertEqual(Client.clean(many)?.count, 30)
        XCTAssertTrue(Client.hasCampaign(URL(string: "notification://open?utm_source=notification")!))
        XCTAssertTrue(Client.isBlocked("debug.tap", ["debug.*"]))
        XCTAssertFalse(Client.isBlocked("Signup done", ["Signup"]))
    }
}
