import Foundation

/// Display geometry on the weekly capacity scale. The default is an assumption, not quota evidence.
public struct UsageAllowanceMeterLayout: Equatable, Sendable {
    public static let assumedRatio = 0.1

    public let estimate: UsageAllowanceEstimate?
    public var ratio: Double { estimate?.ratio ?? Self.assumedRatio }
    public let weeklyRemaining: Double
    public let trackWidth: Double
    public let remainingWidth: Double
    public var offset: Double { weeklyRemaining - trackWidth }

    /// Widths and offsets are fractions of the full weekly bar.
    public init(fiveHour: UsageWindow, weekly: UsageWindow,
                calibration: UsageAllowanceCalibration?, at now: Date) {
        let estimate = calibration?.estimate(at: now)
        let ratio = estimate?.ratio ?? Self.assumedRatio
        self.estimate = estimate
        weeklyRemaining = 1 - weekly.fraction
        trackWidth = min(ratio, weeklyRemaining)
        remainingWidth = min(ratio * (1 - fiveHour.fraction), weeklyRemaining)
    }
}
