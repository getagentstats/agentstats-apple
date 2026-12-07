# agentstats-apple

App analytics for Mac, iPhone, iPad, Apple Watch, Apple TV and Vision Pro, on [AgentStats](https://agentstats.io): where people come from, which screens they use, what they do, by country, device, OS and app version. If your app also runs an MCP server, put it in the same project ([agentstats-swift](https://github.com/getagentstats/agentstats-swift)) to see what agents do with it next to how people use it.

No advertising id, no IDFV, and no App Tracking Transparency prompt: the SDK makes a random install id, and the server keeps only a daily-salted hash of it. A privacy manifest is included.

```swift
// Xcode → File → Add Package Dependencies…, or in Package.swift:
.package(url: "https://github.com/getagentstats/agentstats-apple", from: "0.2.0")
// target dependency: .product(name: "AgentStatsApp", package: "agentstats-apple")
```

```swift
import AgentStatsApp

@main
struct AcmeApp: App {
    init() {
        AgentStats.configure("al_app_…")   // the app's Settings → Setup
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { AgentStats.open($0) }   // deep links: source and UTM tags
        }
    }
}
```

Name screens the way people would. Each appearance is a screen view, shown as a path (`/Settings`):

```swift
SettingsView().trackScreen("Settings")          // SwiftUI
AgentStats.screen("Settings")                   // UIKit / AppKit, in viewDidAppear
```

Goals, counters, errors and install properties:

```swift
AgentStats.track("Signup", ["plan": "pro"])          // a goal, on the screen last viewed
AgentStats.track("Export", value: 4.2)               // with a number
AgentStats.startTimer("Export"); …; AgentStats.track("Export")   // timed: value = seconds in between
AgentStats.count("query.run")                        // used all day: added up on the device
AgentStats.error(error)                              // handled errors, grouped by type
AgentStats.set("plan", "pro")                        // an install property, to filter everything by
AgentStats.openNotification(userInfo)                // opened from a push notification
AgentStats.isEnabled = false                         // consent / in-app privacy switch, remembered
AgentStats.reset()                                   // a new install id (logging out)
```

Automatic: sessions, one active event per day (weekly and monthly actives without an id), install and update events, crashes (a session that didn't end cleanly), time in the app, launch time, MetricKit's hang rate and abnormal exits (iOS, iPadOS, Mac Catalyst and visionOS), Apple Search Ads campaigns of new installs, the model, where the app came from (App Store, TestFlight, direct, Setapp), dark mode and accessibility settings.

## What it records

Everything is on the app's **Analytics** page: active installs over any range, daily, weekly and monthly actives, retention by install week, versions with crash-free sessions and launch time, feature use, errors, install sources, devices, and your install properties. Development builds are tagged and left out unless you pick them. See the [ingest protocol](https://agentstats.io/docs/apps/protocol) for exactly what's sent.

## How it works

Calls return at once and never throw. Events are queued on disk and sent in gzipped batches from a background queue: at 20 events, every 10 seconds while the app is in use (only full batches on Low Data Mode or cellular), and when it goes to the background (with background time on iOS). Each event has an id, so a retried batch isn't counted twice. Offline events are sent when the network is back, up to 7 days late. A session ends after 30 minutes in the background or idle, or when a link with `utm_*` parameters opens the app. The dashboard can turn recording off, change the send interval or block events without a release.

Options (`AgentStats.configure(key, options: .init(...))`): `flushInterval`, `flushAt`, `maxBatch`, `maxQueue`, `trackLifecycle`, `autoTrackScreens` (UIKit), `trackPerformance`, `captureErrorMessages`, `captureAccessibility`, `searchAdsAttribution`, `optOutByDefault`, `appGroup` (share the install id with extensions), `environment`, `installDate`, `beforeSend`, `debug`.

Requires iOS 15, macOS 12, watchOS 8, tvOS 15 or visionOS 1. No dependencies.

```sh
swift test
AGENTSTATS_KEY=al_app_… swift run AgentStatsAppExample   # sends a few events
```
