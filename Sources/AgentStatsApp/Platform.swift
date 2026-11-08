import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import AppKit
#endif
#if os(watchOS)
import WatchKit
#endif
#if canImport(AdServices)
import AdServices
#endif

/// What runs the app. The OS from compile-time checks, the device class and model from the hardware
/// identifier, the build's environment and channel from the build configuration and the App Store
/// receipt, the versions from the bundle. Nothing here needs the main thread except `appearance()`.
enum Platform {
    static func device(bundle: Bundle = .main, environment: AgentStats.Environment? = nil) -> DeviceInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
        let (os, type) = osAndType()
        let info = bundle.infoDictionary ?? [:]
        let (channel, env) = channelAndEnvironment(bundle: bundle)
        return DeviceInfo(
            os: os, osVersion: osVersion, type: type, model: model(), width: nil,
            locale: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"),
            timezone: TimeZone.current.identifier,
            appVersion: info["CFBundleShortVersionString"] as? String,
            build: info["CFBundleVersion"] as? String,
            channel: channel,
            env: environment?.rawValue ?? env
        )
    }

    private static func osAndType() -> (String, String) {
        #if os(visionOS)
        return ("visionOS", "Headset")
        #elseif os(watchOS)
        return ("watchOS", "Watch")
        #elseif os(tvOS)
        return ("tvOS", "TV")
        #elseif targetEnvironment(macCatalyst)
        return ("macOS", "Desktop")
        #elseif os(iOS)
        if ProcessInfo.processInfo.isiOSAppOnMac { return ("macOS", "Desktop") }
        return model().hasPrefix("iPad") ? ("iPadOS", "Tablet") : ("iOS", "Mobile")
        #elseif os(macOS)
        return ("macOS", "Desktop")
        #else
        return ("Other", "Desktop")
        #endif
    }

    /// The hardware model: iPhone17,1 or Mac15,3; the simulated one in the simulator.
    static func model() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        #if os(macOS) || targetEnvironment(macCatalyst)
        var size = 0
        if sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 {
            var buffer = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 {
                return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        #endif
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Where the app came from and what kind of build it is: Xcode / simulator builds are development,
    /// a sandbox receipt is TestFlight, an App Store receipt the App Store; a Mac app without one was
    /// downloaded directly (or came from Setapp).
    static func channelAndEnvironment(bundle: Bundle) -> (String, String) {
        #if DEBUG
        return ("xcode", "development")
        #else
        #if targetEnvironment(simulator)
        return ("xcode", "development")
        #else
        // Through KVC: appStoreReceiptURL is deprecated, but still the only synchronous way to tell.
        let receipt = bundle.value(forKey: "appStoreReceiptURL") as? URL
        if receipt?.lastPathComponent == "sandboxReceipt" { return ("testflight", "testflight") }
        #if os(macOS)
        if bundle.bundleIdentifier?.hasSuffix("-setapp") == true { return ("setapp", "production") }
        if let receipt, FileManager.default.fileExists(atPath: receipt.path) { return ("app_store", "production") }
        return ("mac_direct", "production")
        #else
        return ("app_store", "production")
        #endif
        #endif
        #endif
    }

    /// Dark mode and the accessibility settings that are on. Reads UI state, so on the main thread.
    @MainActor
    static func appearance() -> (dark: Bool?, a11y: [String]) {
        var flags: [String] = []
        #if canImport(UIKit) && !os(watchOS)
        if UIAccessibility.isVoiceOverRunning { flags.append("screen_reader") }
        if UIAccessibility.isBoldTextEnabled { flags.append("bold_text") }
        if UIAccessibility.isReduceMotionEnabled { flags.append("reduce_motion") }
        if UIAccessibility.isDarkerSystemColorsEnabled { flags.append("high_contrast") }
        #if !os(tvOS)
        let size = UIApplication.shared.preferredContentSizeCategory
        if size.isAccessibilityCategory || size >= .extraLarge { flags.append("large_text") }
        #endif
        let style = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.traitCollection.userInterfaceStyle }.first
        return (style.map { $0 == .dark }, flags)
        #elseif canImport(AppKit)
        if NSWorkspace.shared.isVoiceOverEnabled { flags.append("screen_reader") }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { flags.append("reduce_motion") }
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { flags.append("high_contrast") }
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]).map { $0 == .darkAqua }
        return (dark, flags)
        #else
        return (nil, flags)
        #endif
    }

    /// When this process started (ms), for launch time. Nil when the system started it early to prewarm it.
    static func processStart() -> Int64? {
        if ProcessInfo.processInfo.environment["ActivePrewarm"] == "1" { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Int64(start.tv_sec) * 1000 + Int64(start.tv_usec) / 1000
    }

    /// Apple Search Ads: the token the server exchanges for the install's campaign. No tracking prompt needed.
    static func searchAdsToken() -> String? {
        #if canImport(AdServices) && !os(tvOS) && !os(watchOS)
        if #available(iOS 14.3, macOS 11.1, macCatalyst 14.3, visionOS 1.0, *) {
            return try? AAAttribution.attributionToken()
        }
        #endif
        return nil
    }

    /// Calls `onChange` with whether the connection is constrained (Low Data Mode) or expensive (cellular, hotspot).
    static func monitorNetwork(_ onChange: @escaping @Sendable (Bool) -> Void) -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in onChange(path.isConstrained || path.isExpensive) }
        monitor.start(queue: DispatchQueue(label: "agentstats.network", qos: .utility))
        return monitor
    }

    /// Lifecycle notifications: `background` when the app leaves the foreground (given the extra seconds
    /// iOS grants to finish sending), `foreground` when it's back, `cleanExit` when it closes or is
    /// suspended normally (on iOS going to the background is that; on a Mac only quitting is).
    static func observeLifecycle(
        background: @escaping @Sendable (_ done: @escaping @Sendable () -> Void) -> Void,
        foreground: @escaping @Sendable () -> Void,
        cleanExit: @escaping @Sendable () -> Void
    ) -> [NSObjectProtocol] {
        let center = NotificationCenter.default
        var tokens: [NSObjectProtocol] = []
        #if canImport(UIKit) && !os(watchOS)
        tokens.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            cleanExit()
            Task { @MainActor in
                let task = BackgroundTask()
                task.begin()
                background { Task { @MainActor in task.end() } }
            }
        })
        tokens.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in foreground() })
        tokens.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in cleanExit() })
        #elseif os(watchOS)
        tokens.append(center.addObserver(forName: WKApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            cleanExit()
            background {}
        })
        tokens.append(center.addObserver(forName: WKApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in foreground() })
        #elseif canImport(AppKit)
        // A Mac app keeps running when it isn't frontmost, so only quitting is a clean exit.
        tokens.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in background {} })
        tokens.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            background {}
            cleanExit()
        })
        tokens.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in foreground() })
        #endif
        return tokens
    }
}

#if canImport(UIKit) && !os(watchOS)
/// Extra time in the background to send the queue, ended when sending finishes or time runs out.
@MainActor
private final class BackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "AgentStats") { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif
