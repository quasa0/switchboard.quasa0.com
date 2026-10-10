import XCTest
@testable import SwitchboardCore

final class UsageAllowanceMeterLayoutTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func window(_ used: Double) -> UsageWindow {
        UsageWindow(utilization: used, resetsAt: now.addingTimeInterval(5 * 3600))
    }

    private func measuredUsage() -> UsageSnapshot {
        var previous: UsageSnapshot?
        for index in 0...3 {
            var usage = UsageSnapshot(fiveHour: window(Double(index * 30)),
                sevenDay: window(20 + Double(index) * 2.1),
                fetchedAt: now.addingTimeInterval(Double(index - 3) * 300))
            usage.allowanceCalibration = .updated(previous: previous, usage: usage, plan: "synthetic-plan")
            previous = usage
        }
        return previous!
    }

    func testAssumedTenPercentScaleAlignsBothRightEdgesAndKeepsReportedUsage() {
        let layout = UsageAllowanceMeterLayout(fiveHour: window(40), weekly: window(25),
            calibration: nil, at: now)
        XCTAssertNil(layout.estimate)
        XCTAssertEqual(layout.ratio, 0.1)
        XCTAssertEqual(layout.trackWidth, 0.1)
        XCTAssertEqual(layout.remainingWidth, 0.06, accuracy: 0.000_001)
        XCTAssertEqual(layout.offset + layout.trackWidth, 0.75, accuracy: 0.000_001)
        // The remaining segment is trailing-aligned within its track.
        XCTAssertEqual(layout.offset + (layout.trackWidth - layout.remainingWidth) + layout.remainingWidth,
            layout.weeklyRemaining, accuracy: 0.000_001)
    }

    func testUnqualifiedEvidenceUsesAssumptionWithoutCreatingEstimate() {
        var usage = UsageSnapshot(fiveHour: window(10), sevenDay: window(1), fetchedAt: now)
        usage.allowanceCalibration = .updated(previous: nil, usage: usage, plan: "synthetic-plan")
        let layout = UsageAllowanceMeterLayout(fiveHour: usage.fiveHour!, weekly: usage.sevenDay!,
            calibration: usage.allowanceCalibration, at: now)
        XCTAssertNil(layout.estimate)
        XCTAssertEqual(layout.ratio, 0.1)
        XCTAssertEqual(usage.allowanceCalibration?.intervalCount, 0)
        XCTAssertNil(usage.allowanceCalibration?.estimate(at: now))
    }

    func testLearnedSevenPercentScaleReplacesAssumption() throws {
        let usage = measuredUsage()
        let layout = UsageAllowanceMeterLayout(fiveHour: usage.fiveHour!, weekly: usage.sevenDay!,
            calibration: usage.allowanceCalibration, at: now)
        XCTAssertEqual(try XCTUnwrap(layout.estimate).intervalCount, 3)
        XCTAssertEqual(layout.ratio, 0.07, accuracy: 0.000_001)
        XCTAssertEqual(layout.trackWidth, 0.07, accuracy: 0.000_001)
        XCTAssertEqual(layout.remainingWidth, 0.007, accuracy: 0.000_001)
        XCTAssertEqual(layout.offset + layout.trackWidth, 0.737, accuracy: 0.000_001)
    }

    func testUnavailableEstimateReturnsToExplicitAssumption() {
        let usage = measuredUsage()
        let layout = UsageAllowanceMeterLayout(fiveHour: usage.fiveHour!, weekly: usage.sevenDay!,
            calibration: usage.allowanceCalibration, at: now.addingTimeInterval(601))
        XCTAssertNil(layout.estimate)
        XCTAssertEqual(layout.ratio, 0.1)
    }

    func testAssumedAndLearnedBarsClipToWeeklyRemainder() {
        let usage = measuredUsage()
        for calibration in [nil, usage.allowanceCalibration] {
            let layout = UsageAllowanceMeterLayout(fiveHour: window(20), weekly: window(96),
                calibration: calibration, at: now)
            XCTAssertEqual(layout.trackWidth, 0.04, accuracy: 0.000_001)
            XCTAssertEqual(layout.remainingWidth, 0.04, accuracy: 0.000_001)
            XCTAssertEqual(layout.offset, 0)
        }
    }

    func testExhaustedWindowsHaveZeroAvailableLength() {
        let fiveHourExhausted = UsageAllowanceMeterLayout(fiveHour: window(100), weekly: window(25),
            calibration: nil, at: now)
        XCTAssertEqual(fiveHourExhausted.trackWidth, 0.1)
        XCTAssertEqual(fiveHourExhausted.remainingWidth, 0)
        let weeklyExhausted = UsageAllowanceMeterLayout(fiveHour: window(0), weekly: window(100),
            calibration: nil, at: now)
        XCTAssertEqual(weeklyExhausted.trackWidth, 0)
        XCTAssertEqual(weeklyExhausted.remainingWidth, 0)
        XCTAssertEqual(weeklyExhausted.offset, 0)
    }
}
