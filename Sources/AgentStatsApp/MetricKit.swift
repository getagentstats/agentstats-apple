import Foundation
// The daily metric reports (MXMetricPayload) are iOS-only: Mac Catalyst and visionOS have them, macOS
// (before the macOS 26 SDK), tvOS and watchOS don't, and the package must build with Xcode 16.
#if canImport(MetricKit) && !os(tvOS) && !os(watchOS) && !os(macOS)
import MetricKit

/// The operating system's own daily report on the app (MetricKit): hangs per foreground hour, and exits
/// that weren't the person quitting (crashes, memory limits, the watchdog killing a slow launch). Sent as
/// `perf` events when a report arrives, usually once a day.
@available(iOS 14.0, macCatalyst 14.0, visionOS 1.0, *)
final class MetricKitReporter: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private let report: @Sendable (String, Double) -> Void

    init(report: @escaping @Sendable (String, Double) -> Void) {
        self.report = report
        super.init()
        MXMetricManager.shared.add(self)
    }

    deinit { MXMetricManager.shared.remove(self) }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            if let hangs = payload.applicationResponsivenessMetrics?.histogrammedApplicationHangTime,
               let foreground = payload.applicationTimeMetrics?.cumulativeForegroundTime.converted(to: .seconds).value, foreground > 60 {
                let hangSeconds = Self.total(hangs)
                report("hang_rate", hangSeconds / (foreground / 3600))
            }
            if let exits = payload.applicationExitMetrics?.foregroundExitData {
                let abnormal = exits.cumulativeAbnormalExitCount + exits.cumulativeBadAccessExitCount + exits.cumulativeIllegalInstructionExitCount
                if abnormal > 0 { report("exits_abnormal", Double(abnormal)) }
                if exits.cumulativeMemoryResourceLimitExitCount > 0 { report("exits_memory", Double(exits.cumulativeMemoryResourceLimitExitCount)) }
                if exits.cumulativeAppWatchdogExitCount > 0 { report("exits_watchdog", Double(exits.cumulativeAppWatchdogExitCount)) }
            }
        }
    }

    /// Seconds in a duration histogram: each bucket's middle times its count.
    private static func total(_ histogram: MXHistogram<UnitDuration>) -> Double {
        var seconds = 0.0
        let buckets = histogram.bucketEnumerator
        while let bucket = buckets.nextObject() as? MXHistogramBucket<UnitDuration> {
            let mid = (bucket.bucketStart.converted(to: .seconds).value + bucket.bucketEnd.converted(to: .seconds).value) / 2
            seconds += mid * Double(bucket.bucketCount)
        }
        return seconds
    }
}
#endif
