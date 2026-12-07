import Foundation
import Network

/// App analytics for Mac, iPhone, iPad, Apple Watch, Apple TV and Vision Pro, shown on the app's Analytics
/// page in AgentStats (screens, goals, active installs, retention, versions, crashes, launch time).
/// No advertising id and no tracking prompt.
///
/// ```swift
/// AgentStats.configure("al_app_…")              // once, at launch
/// SettingsView().trackScreen("Settings")        // a screen view each time it appears
/// AgentStats.track("Signup", ["plan": "pro"])   // a goal
/// AgentStats.count("query.run")                 // a feature used all day: added up on the device
/// AgentStats.set("plan", "pro")                 // an install property, to filter everything by
/// ```
///
/// Everything is queued on disk and sent in batches from the background, so calls return at once and
/// never throw. See https://agentstats.io/docs/apps/protocol for what's sent.
public enum AgentStats {
    public static let version = "0.2.0"

    /// What kind of build this is. Development builds are left out of the dashboard unless asked for.
    public enum Environment: String, Sendable {
        case production, testflight, development
    }

    public struct Options: Sendable {
        /// How often the queue is sent while the app is in use, in seconds. The dashboard can override it.
        public var flushInterval: TimeInterval
        /// Send as soon as this many events are queued.
        public var flushAt: Int
        /// At most this many events per request.
        public var maxBatch: Int
        /// Keep at most this many events while offline; the oldest go first.
        public var maxQueue: Int
        /// Install, update and crash events, time in the app, and sending when the app leaves the foreground.
        public var trackLifecycle: Bool
        /// UIKit: a screen view for each view controller that appears (SwiftUI uses `.trackScreen()`).
        public var autoTrackScreens: Bool
        /// Launch time, and MetricKit's daily hang rate and abnormal exits.
        public var trackPerformance: Bool
        /// Send `Error`s' descriptions with `AgentStats.error()`. Off by default: they can hold personal data.
        public var captureErrorMessages: Bool
        /// Dark mode and accessibility settings (VoiceOver, larger text, reduce motion…).
        public var captureAccessibility: Bool
        /// Apple Search Ads campaign of new installs (no tracking prompt needed).
        public var searchAdsAttribution: Bool
        /// Record nothing until `AgentStats.isEnabled = true` (consent first).
        public var optOutByDefault: Bool
        /// Share the install id with your extensions and widgets (an App Group identifier).
        public var appGroup: String?
        /// Override the build's environment, worked out from the build configuration and receipt otherwise.
        public var environment: Environment?
        /// When this install happened, for retention cohorts, if your app knows it from before the SDK.
        public var installDate: Date?
        /// Sees every screen view, goal and error before it's queued: change it, or return nil to drop it.
        public var beforeSend: (@Sendable (EventDraft) -> EventDraft?)?
        /// Print what's recorded and sent to the console.
        public var debug: Bool

        public init(
            flushInterval: TimeInterval = 10, flushAt: Int = 20, maxBatch: Int = 100, maxQueue: Int = 1000,
            trackLifecycle: Bool = true, autoTrackScreens: Bool = false, trackPerformance: Bool = true,
            captureErrorMessages: Bool = false, captureAccessibility: Bool = true, searchAdsAttribution: Bool = true,
            optOutByDefault: Bool = false, appGroup: String? = nil, environment: Environment? = nil, installDate: Date? = nil,
            beforeSend: (@Sendable (EventDraft) -> EventDraft?)? = nil, debug: Bool = false
        ) {
            self.flushInterval = flushInterval
            self.flushAt = flushAt
            self.maxBatch = maxBatch
            self.maxQueue = maxQueue
            self.trackLifecycle = trackLifecycle
            self.autoTrackScreens = autoTrackScreens
            self.trackPerformance = trackPerformance
            self.captureErrorMessages = captureErrorMessages
            self.captureAccessibility = captureAccessibility
            self.searchAdsAttribution = searchAdsAttribution
            self.optOutByDefault = optOutByDefault
            self.appGroup = appGroup
            self.environment = environment
            self.installDate = installDate
            self.beforeSend = beforeSend
            self.debug = debug
        }
    }

    /// Where events go: AgentStats. Not an option; `AGENTSTATS_URL` (undocumented, e.g. in an Xcode scheme)
    /// is for AgentStats' own development and tests.
    static func ingestURL(_ base: String?) -> URL {
        var b = base.flatMap { $0.isEmpty ? nil : $0 } ?? "https://agentstats.io"
        while b.hasSuffix("/") { b.removeLast() }
        return URL(string: b + "/api/ingest/app") ?? URL(string: "https://agentstats.io/api/ingest/app")!
    }

    /// Start recording. Call once, as early as you can (your App's `init`, or
    /// `application(_:didFinishLaunchingWithOptions:)`). Calling it again replaces the setup.
    public static func configure(_ key: String, options: Options = .init()) {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("al_app_") else {
            print("[AgentStats] configure() needs the app's key (al_app_…) from Project settings → Setup → Apps; nothing will be recorded.")
            return
        }
        let defaults = options.appGroup.flatMap { UserDefaults(suiteName: $0) } ?? .standard
        let store = DefaultsStore(defaults)
        if let date = options.installDate, store.string("agentstats.installWeek") == nil {
            store.set(Days.monday(Int64(date.timeIntervalSince1970 * 1000)), "agentstats.installWeek")
        }
        let existing = store.string("agentstats.install").flatMap { $0.count >= 8 ? $0 : nil }
        let install = existing ?? Client.randomId()
        if existing == nil { store.set(install, "agentstats.install") }
        let consent = store.string("agentstats.consent") ?? (defaults.bool(forKey: "agentstats.optOut") ? "denied" : nil)
        let enabled = consent == "granted" || (consent == nil && !options.optOutByDefault)

        let directory = options.appGroup.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }?.appendingPathComponent("Library/Caches", isDirectory: true)
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        // One queue per process, so an app and its extensions never write the same file.
        let file = directory?.appendingPathComponent("agentstats", isDirectory: true)
            .appendingPathComponent("queue-\(key.suffix(8))-\(Bundle.main.bundleIdentifier ?? "app").json")
        var config = Client.Config()
        config.flushAt = max(1, options.flushAt)
        config.maxBatch = min(200, max(1, options.maxBatch))
        config.maxQueue = max(10, options.maxQueue)
        config.captureErrorMessages = options.captureErrorMessages
        config.beforeSend = options.beforeSend
        config.debug = options.debug
        let client = Client(
            install: install,
            device: Platform.device(environment: options.environment),
            transport: HTTPTransport(endpoint: ingestURL(ProcessInfo.processInfo.environment["AGENTSTATS_URL"]), key: key, session: .shared),
            store: store,
            queueFile: file,
            enabled: enabled,
            config: config
        )
        state.install(client, options: options)
        if options.trackLifecycle {
            let token = existing == nil && options.searchAdsAttribution ? Platform.searchAdsToken() : nil
            client.launch(isNewInstall: existing == nil, adToken: token)
        }
    }

    /// A screen view. Name screens the way people would ("Home", "Settings", "Checkout"); they're
    /// shown as paths (`/Settings`), so `"Settings/Billing"` reads as a sub-page.
    public static func screen(_ name: String, _ props: [String: PropValue]? = nil) {
        guard let client = state.client else { return }
        client.screen(name, props: props)
        state.firstScreen(client)
    }

    /// A custom event (a goal): something that matters, like a signup or an export. It's counted on
    /// the screen last viewed. `value` is a number that goes with it (a size, an amount); a timer started
    /// with `startTimer(name)` gives it the seconds since. Never put personal data in names or properties.
    public static func track(_ name: String, _ props: [String: PropValue]? = nil, value: Double? = nil) {
        state.client?.track(name, props: props, value: value)
    }

    /// Start timing an event; `track(name)` sends it with the seconds since as its value.
    public static func startTimer(_ name: String) {
        state.client?.startTimer(name)
    }

    /// Something used all the time (a query run, a key pressed): added up on the device and sent as one
    /// total per counter every 30 minutes and when the app leaves the foreground.
    public static func count(_ name: String, by amount: Int = 1) {
        state.client?.count(name, by: amount)
    }

    /// A handled error, grouped by its type (`domain code` for NSError, so `NSURLErrorDomain -1009`). Its
    /// description is sent only with `captureErrorMessages`.
    public static func error(_ error: Error, _ props: [String: PropValue]? = nil) {
        let ns = error as NSError
        let isObjC = type(of: error) is NSError.Type
        let name = isObjC ? "\(ns.domain) \(ns.code)" : String(describing: type(of: error))
        state.client?.error(name: name, message: String(describing: error), props: props)
    }

    /// A handled error by name, with an optional message (sent only with `captureErrorMessages`).
    public static func error(_ name: String, message: String? = nil, _ props: [String: PropValue]? = nil) {
        state.client?.error(name: name, message: message, props: props)
    }

    /// An install property (plan, an experiment's variant), sent with everything until changed; nil
    /// removes it. Every number on the dashboard can be filtered by it. Up to 20.
    public static func set(_ key: String, _ value: String?) {
        state.client?.setTrait(key, value)
    }

    /// Several install properties at once.
    public static func set(_ traits: [String: String?]) {
        for (k, v) in traits { set(k, v) }
    }

    /// The app was opened by a link (`.onOpenURL`, `onContinueUserActivity`, the launch options). Its
    /// `ref`, `source` and `utm_*` parameters become the visit's source and UTM tags.
    /// `referrer`: who sent the person, as a website URL or the opening app's bundle id.
    public static func open(_ url: URL, referrer: String? = nil) {
        state.client?.open(url: url, referrer: referrer)
    }

    /// The app was opened from a push notification: a new visit whose source is the notification and
    /// whose campaign is the payload's `utm_campaign` or `campaign`.
    public static func openNotification(_ userInfo: [AnyHashable: Any] = [:]) {
        var parts = URLComponents(string: "notification://open")!
        let campaign = (userInfo["utm_campaign"] ?? userInfo["campaign"]).map { "\($0)" }
        parts.queryItems = [URLQueryItem(name: "utm_source", value: "notification"), URLQueryItem(name: "utm_medium", value: "push")]
            + (campaign.map { [URLQueryItem(name: "utm_campaign", value: $0)] } ?? [])
        if let url = parts.url { state.client?.open(url: url, referrer: nil) }
    }

    /// Turn tracking on or off for this install (consent, or an in-app privacy setting). Off forgets
    /// what's queued; it's remembered across launches.
    public static var isEnabled: Bool {
        get { state.client?.isEnabled ?? (UserDefaults.standard.string(forKey: "agentstats.consent") == "granted") }
        set {
            state.store?.set(newValue ? "granted" : "denied", "agentstats.consent")
            state.client?.setEnabled(newValue)
        }
    }

    /// A new install id, without install properties (logging out, a shared device).
    public static func reset() {
        _ = state.client?.reset()
    }

    /// Send what's queued now, for example before the app is suspended in a way the SDK can't see.
    public static func flush() async {
        state.client?.summaries(force: true)
        await state.client?.flush()
    }

    private static let state = State()

    /// The running client, its timer, observers and monitors.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var _client: Client?
        private var _store: StateStore?
        private var timer: DispatchSourceTimer?
        private var interval: TimeInterval = 10
        private var observers: [NSObjectProtocol] = []
        private var network: NWPathMonitor?
        private var metrics: AnyObject?
        private var launchStart: Int64?

        var client: Client? { lock.lock(); defer { lock.unlock() }; return _client }
        var store: StateStore? { lock.lock(); defer { lock.unlock() }; return _store }

        func install(_ client: Client, options: Options) {
            lock.lock()
            timer?.cancel()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            network?.cancel()
            _client = client
            _store = nil
            interval = max(options.flushInterval, 1)
            launchStart = options.trackPerformance ? Platform.processStart() : nil
            lock.unlock()

            client.onFlushInterval = { [weak self] seconds in self?.schedule(seconds ?? options.flushInterval) }
            schedule(options.flushInterval)
            let monitor = Platform.monitorNetwork { [weak client] constrained in client?.setConstrained(constrained) }
            var tokens: [NSObjectProtocol] = []
            if options.trackLifecycle {
                tokens = Platform.observeLifecycle(
                    background: { [weak client] done in
                        guard let client else { return done() }
                        client.didEnterBackground()
                        Task {
                            await client.flush()
                            done()
                        }
                    },
                    foreground: { [weak client] in
                        client?.willEnterForeground()
                        if options.captureAccessibility { Task { @MainActor in let a = Platform.appearance(); client?.setAppearance(dark: a.dark, a11y: a.a11y) } }
                    },
                    cleanExit: { [weak client] in client?.cleanExit() }
                )
            }
            if options.captureAccessibility {
                Task { @MainActor [weak client] in
                    let a = Platform.appearance()
                    client?.setAppearance(dark: a.dark, a11y: a.a11y)
                }
            }
            #if canImport(UIKit) && !os(watchOS)
            if options.autoTrackScreens { Task { @MainActor in AutoScreens.install() } }
            #endif
            var reporter: AnyObject?
            #if canImport(MetricKit) && !os(tvOS) && !os(watchOS) && !os(macOS)
            if options.trackPerformance, #available(iOS 14.0, macCatalyst 14.0, visionOS 1.0, *) {
                reporter = MetricKitReporter { [weak client] name, value in client?.perf(name, value: value) }
            }
            #endif

            lock.lock()
            observers = tokens
            network = monitor
            metrics = reporter
            _store = DefaultsStore(options.appGroup.flatMap { UserDefaults(suiteName: $0) } ?? .standard)
            lock.unlock()
        }

        /// The first screen view after launch: launch time from process start, once.
        func firstScreen(_ client: Client) {
            lock.lock()
            let start = launchStart
            launchStart = nil
            lock.unlock()
            guard let start else { return }
            let ms = Int64(Date().timeIntervalSince1970 * 1000) - start
            if ms > 0 && ms < 60_000 { client.perf("launch_ms", value: Double(ms)) }
        }

        private func schedule(_ seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            timer?.cancel()
            let client = _client
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            t.schedule(deadline: .now() + 2, repeating: max(seconds, 1), leeway: .seconds(2))
            t.setEventHandler { [weak client] in
                guard let client else { return }
                Task { await client.tick() }
            }
            t.resume()
            timer = t
        }
    }
}
