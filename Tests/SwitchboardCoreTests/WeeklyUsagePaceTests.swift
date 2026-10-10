import XCTest
@testable import SwitchboardCore

final class WeeklyUsagePaceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_900_000_000)
    private var end: Date { start.addingTimeInterval(WeeklyUsagePace.windowDuration) }

    private func pace(used: Double, elapsed: Double) -> WeeklyUsagePace? {
        WeeklyUsagePace(weekly: .init(utilization: used, resetsAt: end),
            at: start.addingTimeInterval(WeeklyUsagePace.windowDuration * elapsed))
    }

    func testEvenPaceMovesFromFullToEmptyOverTheWeek() throws {
        for elapsed in [0.0, 0.25, 0.5, 0.75, 0.999] {
            let value = try XCTUnwrap(pace(used: elapsed * 100, elapsed: elapsed))
            XCTAssertEqual(value.expectedRemaining, 1 - elapsed, accuracy: 0.000_001)
            XCTAssertEqual(value.differencePoints, 0, accuracy: 0.000_001)
            XCTAssertEqual(value.position, .even)
        }
    }

    func testBelowPaceMeansAvailableBarEndsToRightOfMarker() throws {
        let value = try XCTUnwrap(pace(used: 30, elapsed: 0.5))
        XCTAssertEqual(value.expectedRemaining, 0.5)
        XCTAssertEqual(value.differencePoints, -20)
        XCTAssertEqual(value.position, .under)
        XCTAssertGreaterThan(1 - 0.3, value.expectedRemaining)
    }

    func testAbovePaceMeansAvailableBarEndsToLeftOfMarker() throws {
        let value = try XCTUnwrap(pace(used: 70, elapsed: 0.5))
        XCTAssertEqual(value.differencePoints, 20)
        XCTAssertEqual(value.position, .over)
        XCTAssertLessThan(1 - 0.7, value.expectedRemaining)
    }

    func testOnePointToleranceAvoidsOverstatingRoundedCounters() {
        for used in [49.0, 50, 51] { XCTAssertEqual(pace(used: used, elapsed: 0.5)?.position, .even) }
        XCTAssertEqual(pace(used: 48.9, elapsed: 0.5)?.position, .under)
        XCTAssertEqual(pace(used: 51.1, elapsed: 0.5)?.position, .over)
    }

    func testMissingElapsedAndOutOfWindowDeadlinesHaveNoBaseline() {
        XCTAssertNil(WeeklyUsagePace(weekly: .init(utilization: 30, resetsAt: nil), at: start))
        XCTAssertNil(pace(used: 30, elapsed: -0.01))
        XCTAssertNil(pace(used: 30, elapsed: 1))
        XCTAssertNil(pace(used: 30, elapsed: 1.01))
    }

    func testInvalidReadingsAndDatesHaveNoBaseline() {
        for used in [-1.0, 101, .nan, .infinity] { XCTAssertNil(pace(used: used, elapsed: 0.5)) }
        for invalid in [Double.nan, .infinity] {
            XCTAssertNil(WeeklyUsagePace(weekly: .init(utilization: 30, resetsAt: Date(timeIntervalSince1970: invalid)), at: start))
            XCTAssertNil(WeeklyUsagePace(weekly: .init(utilization: 30, resetsAt: end), at: Date(timeIntervalSince1970: invalid)))
        }
    }

    func testZeroAndExhaustedUsageRemainDistinct() {
        XCTAssertEqual(pace(used: 0, elapsed: 0.5)?.differencePoints, -50)
        XCTAssertEqual(pace(used: 100, elapsed: 0.5)?.differencePoints, 50)
    }
}
