import Foundation

/// One queued event, as sent (see https://github.com/getagentstats/spec/blob/main/APP_PROTOCOL.md).
struct Event: Codable, Sendable, Equatable {
    var id: String
    var type: String
    var name: String
    var screen: String?
    var ts: Int64
    var session: String
    var sessionStart: Int64
    var url: String?
    var referrer: String?
    var props: [String: PropValue]?
    var value: Double?
    var count: Int?
    var gap: Int?
}

/// The app and device, sent with every batch.
struct DeviceInfo: Codable, Sendable, Equatable {
    var os: String
    var osVersion: String
    var type: String
    var model: String?
    var width: Int?
    var locale: String?
    var timezone: String?
    var appVersion: String?
    var build: String?
    var channel: String?
    var env: String
}

/// Settings from the dashboard, picked up from every response.
struct RemoteConfig: Codable, Sendable, Equatable {
    var enabled: Bool = true
    var flushInterval: Double?
    var blocked: [String] = []
}

/// What came back from the ingest.
enum SendResult: Sendable, Equatable {
    /// Stored (2xx): drop the batch.
    case accepted
    /// Will never be accepted (4xx other than 429): drop the batch.
    case rejected(Int)
    /// Try again later (429, 5xx, no network), after `after` seconds when the server said so.
    case retry(after: TimeInterval?)
}

struct SendResponse: Sendable, Equatable {
    var result: SendResult
    var config: RemoteConfig?
}

protocol Transport: Sendable {
    func send(_ body: Data, gzipped: Bool) async -> SendResponse
}

struct HTTPTransport: Transport {
    let endpoint: URL
    let key: String
    let session: URLSession

    func send(_ body: Data, gzipped: Bool) async -> SendResponse {
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if gzipped { request.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("swift-app/\(AgentStats.version)", forHTTPHeaderField: "X-AgentStats-SDK")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) {
                struct Reply: Decodable { var config: RemoteConfig? }
                return SendResponse(result: .accepted, config: (try? JSONDecoder().decode(Reply.self, from: data))?.config)
            }
            if status == 429 || status >= 500 || status == 0 {
                let after = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                return SendResponse(result: .retry(after: after))
            }
            return SendResponse(result: .rejected(status))
        } catch {
            return SendResponse(result: .retry(after: nil))
        }
    }
}

/// Where the install id, active days, traits and counters are kept between launches.
protocol StateStore: AnyObject, Sendable {
    func string(_ key: String) -> String?
    func set(_ value: String?, _ key: String)
}

final class DefaultsStore: StateStore, @unchecked Sendable {
    private let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
    func string(_ key: String) -> String? { defaults.string(forKey: key) }
    func set(_ value: String?, _ key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

final class MemoryStore: StateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func string(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[key] }
    func set(_ value: String?, _ key: String) { lock.lock(); values[key] = value; lock.unlock() }
}

/// UTC days, as the server counts active installs.
enum Days {
    private static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    static func of(_ ms: Int64) -> String {
        let d = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(ms) / 1000))
        return String(format: "%04d-%02d-%02d", d.year ?? 1970, d.month ?? 1, d.day ?? 1)
    }

    static func date(_ day: String) -> Date? {
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    static func between(_ a: String, _ b: String) -> Int? {
        guard let x = date(a), let y = date(b) else { return nil }
        return calendar.dateComponents([.day], from: x, to: y).day
    }

    /// The Monday of the week `ms` falls in (ISO weeks), for retention cohorts.
    static func monday(_ ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let weekday = calendar.component(.weekday, from: date) // 1 = Sunday
        let back = (weekday + 5) % 7
        return of(ms - Int64(back) * 86_400_000)
    }
}

/// A user-facing event before it's queued, for `beforeSend`.
public struct EventDraft: Sendable {
    public var type: String
    public var name: String
    public var props: [String: PropValue]?
    public var value: Double?
}

/// The queue, sessions, active days, counters and sending, independent of any platform API so it can be
/// tested: the clock, the transport, the state store and the queue file are passed in. Every method is
/// safe to call from any thread; state is behind one lock, and nothing waits on the network holding it.
final class Client: @unchecked Sendable {
    struct Config: Sendable {
        var sessionTimeout: TimeInterval = 30 * 60
        var flushAt = 20
        var maxBatch = 100
        var maxQueue = 1000
        var maxBatchBytes = 900_000
        var summaryInterval: TimeInterval = 30 * 60
        var captureErrorMessages = false
        var beforeSend: (@Sendable (EventDraft) -> EventDraft?)?
        var debug = false
    }

    private struct Session {
        var id: String
        var start: Int64
        var last: Int64
        var url: String?
        var referrer: String?
    }

    private struct Queued: Codable {
        var seq: UInt64
        var event: Event
        var attempts: Int?
    }

    private struct Marker: Codable {
        var session: String
        var sessionStart: Int64
        var version: String?
    }

    private enum Key {
        static let install = "agentstats.install"
        static let installWeek = "agentstats.installWeek"
        static let lastActiveDay = "agentstats.lastActiveDay"
        static let lastVersion = "agentstats.lastVersion"
        static let traits = "agentstats.traits"
        static let marker = "agentstats.running"
        static let counters = "agentstats.counters"
        static let remote = "agentstats.remote"
    }

    private(set) var device: DeviceInfo
    private let transport: Transport
    private let store: StateStore
    private let queueFile: URL?
    private let config: Config
    private let now: @Sendable () -> Int64
    /// Called when the dashboard changes the send interval.
    var onFlushInterval: (@Sendable (TimeInterval?) -> Void)?

    private let lock = NSLock()
    private var install: String
    private var queue: [Queued] = []
    private var seq: UInt64 = 0
    private var session: Session?
    private var screen: String?
    private var backgroundedAt: Int64?
    private var sending = false
    private var retryAt: Int64 = 0
    private var backoff: TimeInterval = 0
    private var enabled: Bool
    private var remote = RemoteConfig()
    private var traits: [String: String] = [:]
    private var counters: [String: Int] = [:]
    private var timers: [String: Int64] = [:]
    private var foregroundSince: Int64?
    private var foregroundMs: Int64 = 0
    private var lastSummary: Int64
    private var lastRemoteCheck: Int64 = 0
    private var markedSession: String?
    private var dark: Bool?
    private var a11y: [String] = []
    private var constrained = false

    init(install: String, device: DeviceInfo, transport: Transport, store: StateStore, queueFile: URL?, enabled: Bool = true, config: Config = .init(), now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.install = install
        self.device = device
        self.transport = transport
        self.store = store
        self.queueFile = queueFile
        self.enabled = enabled
        self.config = config
        self.now = now
        let t = now()
        self.lastSummary = t
        self.foregroundSince = t
        if let data = store.string(Key.traits)?.data(using: .utf8), let saved = try? JSONDecoder().decode([String: String].self, from: data) { traits = saved }
        if let data = store.string(Key.counters)?.data(using: .utf8), let saved = try? JSONDecoder().decode([String: Int].self, from: data) { counters = saved }
        if let data = store.string(Key.remote)?.data(using: .utf8), let saved = try? JSONDecoder().decode(RemoteConfig.self, from: data) { remote = saved }
        if store.string(Key.installWeek) == nil { store.set(Days.monday(t), Key.installWeek) }
        if enabled { load() }
    }

    // MARK: Recording

    func screen(_ name: String, props: [String: PropValue]?) {
        userEvent(type: "screen", name: name, props: props, value: nil)
    }

    /// A goal; a timer started for it becomes its value (seconds).
    func track(_ name: String, props: [String: PropValue]?, value: Double?) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        let started = timers.removeValue(forKey: trimmed)
        lock.unlock()
        let timed = started.map { (Double(now() - $0) / 1000 * 10).rounded() / 10 }
        userEvent(type: "event", name: trimmed, props: props, value: value ?? timed)
    }

    func startTimer(_ name: String) {
        let t = now()
        lock.lock()
        timers[name.trimmingCharacters(in: .whitespacesAndNewlines)] = t
        lock.unlock()
    }

    /// Adds up on the device; sent as one `count` event per counter now and then.
    func count(_ name: String, by amount: Int) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, amount > 0 else { return }
        lock.lock()
        guard enabled, remote.enabled, !Client.isBlocked(name, remote.blocked) else { lock.unlock(); return }
        counters[name, default: 0] += amount
        lock.unlock()
    }

    func error(name: String, message: String?, props: [String: PropValue]?) {
        var p = props ?? [:]
        if config.captureErrorMessages, let message, !message.isEmpty { p["message"] = .string(String(message.prefix(1000))) }
        userEvent(type: "error", name: name, props: p.isEmpty ? nil : p, value: nil)
    }

    /// Install properties, sent with every batch until changed (nil removes one).
    func setTrait(_ key: String, _ value: String?) {
        let key = key.lowercased()
        guard key.range(of: "^[a-z0-9_.]{1,40}$", options: .regularExpression) != nil else { return }
        lock.lock()
        if let value, !value.isEmpty { traits[key] = String(value.prefix(100)) } else { traits[key] = nil }
        if traits.count > 20 { traits.removeValue(forKey: traits.keys.sorted().last!) }
        let encoded = try? JSONEncoder().encode(traits)
        lock.unlock()
        store.set(encoded.flatMap { String(data: $0, encoding: .utf8) }, Key.traits)
    }

    func perf(_ name: String, value: Double) {
        guard value.isFinite else { return }
        system(type: "perf", name: name, value: value)
    }

    /// The app was opened by a link. One with `ref`, `source` or `utm_*` parameters starts a new session
    /// carrying them (a new campaign is a new visit); any other link joins a session that has just started.
    func open(url: URL?, referrer: String?) {
        let t = now()
        lock.lock()
        defer { lock.unlock() }
        guard enabled, remote.enabled else { return }
        let campaign = url.map(Client.hasCampaign) ?? false
        if campaign || session == nil || isExpired(at: t) {
            session = Session(id: Client.randomId(), start: t, last: t, url: url?.absoluteString, referrer: referrer)
        } else if var s = session, s.url == nil, s.referrer == nil, t - s.start < 10_000 {
            s.url = url?.absoluteString
            s.referrer = referrer
            session = s
        }
    }

    private func userEvent(type: String, name rawName: String, props: [String: PropValue]?, value: Double?) {
        var draft = EventDraft(type: type, name: rawName.trimmingCharacters(in: .whitespacesAndNewlines), props: props, value: value)
        if let hook = config.beforeSend {
            guard let changed = hook(draft) else { return }
            draft = changed
        }
        guard !draft.name.isEmpty else { return }
        record(type: draft.type, name: draft.name, props: draft.props, value: draft.value)
    }

    private func system(type: String, name: String, props: [String: PropValue]? = nil, value: Double? = nil, count: Int? = nil) {
        record(type: type, name: name, props: props, value: value, count: count)
    }

    private func record(type: String, name: String, props: [String: PropValue]?, value: Double?, count: Int? = nil) {
        let t = now()
        lock.lock()
        guard enabled, remote.enabled, !Client.isBlocked(name, remote.blocked) else { lock.unlock(); return }
        let s = currentSession(at: t)
        startDayIfNeeded(at: t, session: s)
        if type == "screen" { screen = String(name.prefix(300)) }
        append(Event(
            id: Client.randomId(), type: type, name: String(name.prefix(300)), screen: type == "event" || type == "error" ? screen : nil, ts: t,
            session: s.id, sessionStart: s.start, url: s.url, referrer: s.referrer, props: Client.clean(props),
            value: value.flatMap { $0.isFinite ? $0 : nil }, count: count, gap: nil
        ))
        let mark = markedSession != s.id ? Marker(session: s.id, sessionStart: s.start, version: device.appVersion) : nil
        if mark != nil { markedSession = s.id }
        let full = queue.count >= config.flushAt
        lock.unlock()
        if let mark, let data = try? JSONEncoder().encode(mark) { store.set(String(data: data, encoding: .utf8), Key.marker) }
        log("\(type) \(name)")
        if full { Task { await self.flush() } }
    }

    /// Call with the lock held.
    private func currentSession(at t: Int64) -> Session {
        if session == nil || isExpired(at: t) {
            session = Session(id: Client.randomId(), start: t, last: t)
        }
        session!.last = t
        return session!
    }

    /// The first event of a UTC day: an `active` event with the days since the last active day, and the
    /// previous day's counters and time. Call with the lock held.
    private func startDayIfNeeded(at t: Int64, session s: Session) {
        let today = Days.of(t)
        let last = store.string(Key.lastActiveDay)
        guard last != today else { return }
        if last != nil { summariesLocked(at: t, session: s) }
        let gap = last.flatMap { Days.between($0, today) }.map { max(1, $0) }
        append(Event(id: Client.randomId(), type: "active", name: "day", screen: nil, ts: t, session: s.id, sessionStart: s.start, url: s.url, referrer: s.referrer, props: nil, value: nil, count: nil, gap: gap))
        store.set(today, Key.lastActiveDay)
    }

    /// Counters and foreground time since the last report, as events. Call with the lock held.
    private func summariesLocked(at t: Int64, session s: Session) {
        if let since = foregroundSince {
            foregroundMs += max(0, t - since)
            foregroundSince = t
        }
        if foregroundMs >= 1000 {
            append(Event(id: Client.randomId(), type: "time", name: "foreground", screen: nil, ts: t, session: s.id, sessionStart: s.start, url: s.url, referrer: s.referrer, props: nil, value: Double(foregroundMs), count: nil, gap: nil))
            foregroundMs = 0
        }
        for (name, n) in counters.sorted(by: { $0.key < $1.key }) where n > 0 {
            append(Event(id: Client.randomId(), type: "count", name: name, screen: nil, ts: t, session: s.id, sessionStart: s.start, url: s.url, referrer: s.referrer, props: nil, value: nil, count: n, gap: nil))
        }
        counters = [:]
        lastSummary = t
    }

    /// Sends counters and time if there are any, at most every `summaryInterval` unless forced.
    func summaries(force: Bool = false) {
        let t = now()
        lock.lock()
        guard enabled, remote.enabled, force || Double(t - lastSummary) >= config.summaryInterval * 1000 else { lock.unlock(); return }
        let hasAny = !counters.isEmpty || foregroundMs > 0 || foregroundSince != nil
        guard hasAny else { lastSummary = t; lock.unlock(); return }
        // The last session, even if it's gone quiet: a summary doesn't start a visit of its own.
        let s = session ?? currentSession(at: t)
        startDayIfNeeded(at: t, session: s)
        summariesLocked(at: t, session: s)
        lock.unlock()
    }

    /// Call with the lock held.
    private func append(_ event: Event) {
        seq += 1
        queue.append(Queued(seq: seq, event: event, attempts: nil))
        if queue.count > config.maxQueue { queue.removeFirst(queue.count - config.maxQueue) }
    }

    private func isExpired(at t: Int64) -> Bool {
        guard let s = session else { return true }
        return Double(t - s.last) >= config.sessionTimeout * 1000
    }

    // MARK: Lifecycle

    /// At launch: `install` on the first one, `update` when the version changed, `crash` when the session
    /// before didn't end cleanly. `adToken` is Apple Search Ads' attribution token.
    func launch(isNewInstall: Bool, adToken: String?) {
        let previous = store.string(Key.marker).flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Marker.self, from: $0) }
        store.set(nil, Key.marker)
        let lastVersion = store.string(Key.lastVersion)
        if let version = device.appVersion { store.set(version, Key.lastVersion) }
        if isNewInstall {
            system(type: "lifecycle", name: "install", props: adToken.map { ["adToken": .string($0)] })
        } else if let lastVersion, let version = device.appVersion, lastVersion != version {
            system(type: "lifecycle", name: "update", props: ["from": .string(lastVersion), "to": .string(version)])
        }
        if let previous {
            // Counted against the session that crashed, so crash-free sessions are right.
            let t = now()
            lock.lock()
            if enabled, remote.enabled {
                let s = currentSession(at: t)
                startDayIfNeeded(at: t, session: s)
                append(Event(id: Client.randomId(), type: "lifecycle", name: "crash", screen: nil, ts: t, session: previous.session, sessionStart: previous.sessionStart, url: nil, referrer: nil, props: previous.version.map { ["version": .string($0)] }, value: nil, count: nil, gap: nil))
            }
            lock.unlock()
        }
    }

    /// The app left the foreground: the session clock starts, time and counters are reported.
    func didEnterBackground() {
        let t = now()
        lock.lock()
        backgroundedAt = t
        lock.unlock()
        summaries(force: true)
        lock.lock()
        foregroundSince = nil
        lock.unlock()
        save()
    }

    /// The app is closing or suspended cleanly: the next launch isn't a crash.
    func cleanExit() {
        lock.lock()
        markedSession = nil
        lock.unlock()
        store.set(nil, Key.marker)
    }

    /// Back after 30 minutes or more: the next event starts a new session.
    func willEnterForeground() {
        let t = now()
        lock.lock()
        if let b = backgroundedAt, Double(t - b) >= config.sessionTimeout * 1000 { session = nil }
        backgroundedAt = nil
        foregroundSince = t
        lock.unlock()
    }

    func setAppearance(dark: Bool?, a11y: [String]) {
        lock.lock()
        self.dark = dark
        self.a11y = a11y
        lock.unlock()
    }

    func setConstrained(_ on: Bool) {
        lock.lock()
        constrained = on
        lock.unlock()
    }

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    /// Off: stop recording and forget what's queued. On: record again from the next event.
    func setEnabled(_ on: Bool) {
        lock.lock()
        enabled = on
        if !on { forgetLocked() }
        lock.unlock()
        if !on, let file = queueFile { try? FileManager.default.removeItem(at: file) }
    }

    /// A new install id (logging out, a shared device), without traits; what's queued is still sent.
    func reset() -> String {
        let id = Client.randomId()
        lock.lock()
        install = id
        traits = [:]
        session = nil
        screen = nil
        lock.unlock()
        store.set(id, Key.install)
        store.set(nil, Key.traits)
        store.set(nil, Key.lastActiveDay)
        store.set(Days.monday(now()), Key.installWeek)
        return id
    }

    /// Call with the lock held.
    private func forgetLocked() {
        queue.removeAll()
        session = nil
        screen = nil
        counters = [:]
        timers = [:]
        foregroundMs = 0
    }

    var queuedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.count
    }

    var currentTraits: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return traits
    }

    // MARK: Sending

    /// The timer's tick: counters and time now and then, then the queue, unless the connection is
    /// constrained (Low Data Mode, expensive) and the queue isn't full.
    func tick() async {
        summaries()
        let (wait, disabledCheck) = locked { (constrained && queue.count < config.maxBatch, !remote.enabled && now() - lastRemoteCheck > 3_600_000) }
        if disabledCheck { await checkRemote() }
        if !wait { await flush() }
    }

    /// Send what's queued, a batch at a time, until it's empty or the server says to wait.
    func flush() async {
        while true {
            guard let (batch, body) = takeBatch() else { return }
            let compressed = body.count > 1024 ? Gzip.compress(body) : nil
            let response = await transport.send(compressed ?? body, gzipped: compressed != nil)
            let more = finish(batch, response)
            if case .rejected(let status) = response.result { log("batch rejected with HTTP \(status); dropped \(batch.count) events") }
            save()
            if !more { return }
        }
    }

    /// While the dashboard has recording off: ask for the settings again with an empty batch.
    private func checkRemote() async {
        let body = locked { () -> Data? in
            lastRemoteCheck = now()
            return try? JSONEncoder().encode(makeBody([], attempt: 1))
        }
        guard let body else { return }
        let response = await transport.send(body, gzipped: false)
        if let config = response.config { apply(config) }
    }

    /// The next batch and its body, or nil when there's nothing to send, a send is running or it's too early to retry.
    private func takeBatch() -> ([Queued], Data)? {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, remote.enabled, !sending, !queue.isEmpty, now() >= retryAt else { return nil }
        var batch = Array(queue.prefix(config.maxBatch))
        while true {
            let attempt = (batch.compactMap(\.attempts).max() ?? 0) + 1
            guard let body = try? JSONEncoder().encode(makeBody(batch.map(\.event), attempt: attempt)) else { return nil }
            if body.count <= config.maxBatchBytes || batch.count == 1 {
                sending = true
                return (batch, body)
            }
            batch = Array(batch.prefix(batch.count / 2))
        }
    }

    /// Drop the batch, or keep it and back off. Returns whether there's more to send now.
    private func finish(_ batch: [Queued], _ response: SendResponse) -> Bool {
        let sent = Set(batch.map(\.seq))
        lock.lock()
        sending = false
        switch response.result {
        case .accepted, .rejected:
            queue.removeAll { sent.contains($0.seq) }
            backoff = 0
            retryAt = 0
        case .retry(let after):
            for i in queue.indices where sent.contains(queue[i].seq) { queue[i].attempts = (queue[i].attempts ?? 0) + 1 }
            backoff = min(max(backoff * 2, 10), 300)
            retryAt = now() + Int64(max(after ?? 0, backoff) * 1000)
        }
        let more = !queue.isEmpty && response.result == .accepted
        lock.unlock()
        if let config = response.config { apply(config) }
        return more
    }

    func apply(_ config: RemoteConfig) {
        lock.lock()
        let changedInterval = config.flushInterval != remote.flushInterval
        remote = config
        if !config.enabled { forgetLocked() }
        lock.unlock()
        if let data = try? JSONEncoder().encode(config) { store.set(String(data: data, encoding: .utf8), Key.remote) }
        if changedInterval { onFlushInterval?(config.flushInterval) }
    }

    struct Body: Codable, Equatable {
        struct App: Codable, Equatable { var version: String?; var build: String?; var channel: String? }
        struct Device: Codable, Equatable {
            var os: String; var osVersion: String; var type: String; var model: String?; var width: Int?
            var locale: String?; var timezone: String?; var dark: Bool?; var a11y: [String]?
        }
        var v = 2
        var install: String
        var attempt: Int
        var sentAt: Int64
        var env: String
        var installWeek: String?
        var app: App
        var device: Device
        var traits: [String: String]?
        var events: [Event]
    }

    /// Call with the lock held.
    private func makeBody(_ events: [Event], attempt: Int) -> Body {
        Body(
            install: install, attempt: attempt, sentAt: now(), env: device.env, installWeek: store.string(Key.installWeek),
            app: .init(version: device.appVersion, build: device.build, channel: device.channel),
            device: .init(os: device.os, osVersion: device.osVersion, type: device.type, model: device.model, width: device.width, locale: device.locale, timezone: device.timezone, dark: dark, a11y: a11y.isEmpty ? nil : a11y),
            traits: traits.isEmpty ? nil : traits, events: events
        )
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: The queue on disk

    func save() {
        guard let file = queueFile else { return }
        lock.lock()
        let snapshot = enabled ? queue : []
        let pending = counters
        lock.unlock()
        store.set((try? JSONEncoder().encode(pending)).flatMap { String(data: $0, encoding: .utf8) }, Key.counters)
        do {
            if snapshot.isEmpty {
                try? FileManager.default.removeItem(at: file)
                return
            }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        } catch {
            log("couldn't save the queue: \(error)")
        }
    }

    private func load() {
        guard let file = queueFile, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Queued].self, from: data) else { return }
        queue = Array(saved.suffix(config.maxQueue))
        seq = queue.map(\.seq).max() ?? 0
    }

    // MARK: Helpers

    static func randomId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func hasCampaign(_ url: URL) -> Bool {
        let names = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map { $0.name.lowercased() } ?? []
        return names.contains { $0 == "ref" || $0 == "source" || $0.hasPrefix("utm_") }
    }

    static func isBlocked(_ name: String, _ blocked: [String]) -> Bool {
        blocked.contains { $0.hasSuffix("*") ? name.hasPrefix(String($0.dropLast())) : name == $0 }
    }

    /// At most 30 properties, keys up to 300 characters, strings up to 2,000.
    static func clean(_ props: [String: PropValue]?) -> [String: PropValue]? {
        guard let props, !props.isEmpty else { return nil }
        var out: [String: PropValue] = [:]
        for (k, v) in props.sorted(by: { $0.key < $1.key }).prefix(30) where !k.isEmpty && k.count <= 300 {
            if case .string(let s) = v { out[k] = .string(String(s.prefix(2000))) } else { out[k] = v }
        }
        return out.isEmpty ? nil : out
    }

    private func log(_ message: @autoclosure () -> String) {
        if config.debug { print("[AgentStats] \(message())") }
    }
}
