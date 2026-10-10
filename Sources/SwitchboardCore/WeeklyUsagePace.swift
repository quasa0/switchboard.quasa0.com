import Foundation

/// Compares displayed use with even consumption over the seven days before a weekly reset.
public struct WeeklyUsagePace: Equatable, Sendable {
    public enum Position: Equatable, Sendable { case under, even, over }
    public static let windowDuration: TimeInterval = 7 * 24 * 60 * 60

    public let expectedRemaining: Double
    /// Positive means more capacity was used than the even-use baseline.
    public let differencePoints: Double
    public var position: Position {
        differencePoints > 1 ? .over : differencePoints < -1 ? .under : .even
    }

    public init?(weekly: UsageWindow, at now: Date) {
        guard let reset = weekly.resetsAt,
              now.timeIntervalSinceReferenceDate.isFinite,
              reset.timeIntervalSinceReferenceDate.isFinite,
              weekly.utilization.isFinite, (0...100).contains(weekly.utilization) else { return nil }
        let remainingTime = reset.timeIntervalSince(now)
        guard remainingTime > 0, remainingTime <= Self.windowDuration else { return nil }
        expectedRemaining = remainingTime / Self.windowDuration
        differencePoints = weekly.utilization - (1 - expectedRemaining) * 100
    }
}
