import Foundation
import XCTest
@testable import SwitchboardCore

final class AccountReadinessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private func usage(_ five: Double?, _ week: Double, age: Double = 0, reset: Double = 3600,
                       weeklyReset: Double? = nil) -> UsageSnapshot {
        UsageSnapshot(fiveHour: five.map { .init(utilization: $0, resetsAt: now.addingTimeInterval(reset)) },
            sevenDay: .init(utilization: week, resetsAt: now.addingTimeInterval(weeklyReset ?? reset + 86_400)),
            fetchedAt: now.addingTimeInterval(-age))
    }
    private func account(_ usage: UsageSnapshot) -> SavedAccount {
        SavedAccount(label: "Test", email: "test@example.test", accountUUID: UUID().uuidString,
            organizationUUID: "test", plan: "Pro", usage: usage)
    }
    func testTightestGeneralWindowDeterminesReadiness() {
        let ready = AccountReadiness(usage: usage(20, 70), now: now)
        XCTAssertEqual(ready.status, .ready)
        XCTAssertEqual(ready.remaining!, 30, accuracy: 0.001)
        XCTAssertEqual(ready.limitingWindow, "Weekly")
        XCTAssertEqual(AccountReadiness(usage: usage(95, 20), now: now).status, .limited)
        XCTAssertEqual(AccountReadiness(usage: usage(100, 20), now: now).status, .exhausted)
        XCTAssertEqual(AccountReadiness(usage: usage(nil, 20), now: now).status, .ready)
    }
    func testErrorsOldDataAndElapsedResetsCannotClaimReady() {
        XCTAssertEqual(AccountReadiness(usage: nil, now: now).status, .unknown)
        XCTAssertEqual(AccountReadiness(usage: usage(0, 0), failed: true, now: now).status, .stale)
        XCTAssertEqual(AccountReadiness(usage: usage(0, 0, age: 601), now: now).status, .stale)
        XCTAssertEqual(AccountReadiness(usage: usage(0, 0, reset: -1), now: now).status, .stale)
        XCTAssertEqual(AccountReadiness(usage: usage(0, 0, age: -61), now: now).status, .stale)
    }
    func testEarlierWeeklyDeadlineBeatsMoreRemainingAllowance() {
        let expiringFirst = account(usage(6, 14, weeklyReset: 7 * 86_400))
        let moreRemaining = account(usage(2, 0, weeklyReset: 8 * 86_400))
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [moreRemaining, expiringFirst], now: now), expiringFirst.id)
    }
    func testRecommendationExcludesFailedExhaustedStaleAndElapsedWindows() {
        let usable = account(usage(30, 20, weeklyReset: 3 * 86_400))
        let exhaustedSession = account(usage(100, 0, weeklyReset: 86_400))
        let exhaustedWeek = account(usage(0, 100, weeklyReset: 86_400))
        let old = account(usage(0, 0, age: 601, weeklyReset: 86_400))
        let failed = account(usage(0, 0, weeklyReset: 86_400))
        let elapsed = account(usage(0, 0, weeklyReset: -1))
        let candidates = [exhaustedSession, exhaustedWeek, old, failed, elapsed, usable]
        XCTAssertEqual(AccountReadiness.recommendation(accounts: candidates, failedIDs: [failed.id], now: now), usable.id)
        XCTAssertNil(AccountReadiness.recommendation(accounts: Array(candidates.dropLast()), failedIDs: [failed.id], now: now))
    }
    func testKnownWeeklyDeadlineAllowsDifferentReportedGeneralWindows() {
        let bothWindows = account(usage(10, 10, weeklyReset: 2 * 86_400))
        let weeklyOnly = account(usage(nil, 70, weeklyReset: 86_400))
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [bothWindows, weeklyOnly], now: now), weeklyOnly.id)
    }
    func testMissingWeeklyWindowOrDeadlineCannotClaimExpiryPriority() {
        let known = account(usage(80, 80))
        let fiveHourOnly = account(UsageSnapshot(fiveHour: .init(utilization: 0, resetsAt: now.addingTimeInterval(3600)), fetchedAt: now))
        var missingDeadline = account(usage(0, 0))
        missingDeadline.usage?.sevenDay?.resetsAt = nil
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [fiveHourOnly, missingDeadline, known], now: now), known.id)
        XCTAssertNil(AccountReadiness.recommendation(accounts: [fiveHourOnly, missingDeadline], now: now))
    }
    func testEqualWeeklyDeadlineUsesHeadroomThenSavedOrder() {
        let lowerHeadroom = account(usage(70, 10)), moreHeadroom = account(usage(10, 40))
        let tiedHeadroom = account(usage(40, 10))
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [lowerHeadroom, moreHeadroom], now: now), moreHeadroom.id)
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [moreHeadroom, tiedHeadroom], now: now), moreHeadroom.id)
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [tiedHeadroom, moreHeadroom], now: now), tiedHeadroom.id)
    }
    func testWeeklyDeadlineTakesPriorityOverSessionResetAndNamedLimits() {
        var a = account(usage(30, 10, reset: 3600, weeklyReset: 7200))
        let b = account(usage(30, 10, reset: 7200, weeklyReset: 3600))
        a.usage?.modelScoped = [.init(name: "Special model", window: .init(utilization: 100, resetsAt: nil))]
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [a, b], now: now), b.id)
        XCTAssertEqual(AccountReadiness(usage: a.usage, now: now).status, .ready)
    }
    func testDisplayOrderSortsSixAccountsByWeeklyDeadlineWithUnknownLast() {
        let sixth = account(usage(0, 0, weeklyReset: 6 * 86_400))
        let second = account(usage(0, 0, weeklyReset: 2 * 86_400))
        let fourth = account(usage(0, 0, weeklyReset: 4 * 86_400))
        var unknown = account(usage(0, 0))
        unknown.usage?.sevenDay?.resetsAt = nil
        let first = account(usage(100, 0, age: 601, weeklyReset: 86_400))
        let third = account(usage(0, 0, weeklyReset: 3 * 86_400))
        let accounts = [sixth, second, fourth, unknown, first, third]
        XCTAssertEqual(AccountReadiness.orderedAccounts(accounts: accounts, now: now).map(\.id),
                       [first, second, third, fourth, sixth, unknown].map(\.id))
        XCTAssertEqual(AccountReadiness.recommendation(accounts: accounts, now: now), second.id)
    }
    func testDisplayOrderKeepsEqualDeadlinesAndUnknownRowsInSavedOrder() {
        let a = account(usage(80, 50)), b = account(usage(0, 0))
        let missing = account(UsageSnapshot(fiveHour: .init(utilization: 0, resetsAt: now.addingTimeInterval(3600)), fetchedAt: now))
        let elapsed = account(usage(0, 0, weeklyReset: -1))
        XCTAssertEqual(AccountReadiness.orderedAccounts(accounts: [missing, a, elapsed, b], now: now).map(\.id),
                       [a, b, missing, elapsed].map(\.id))
    }
    func testSwitchMetadataAndUsageChangesCannotReorderDeadlineRows() {
        var a = account(usage(20, 20, weeklyReset: 86_400))
        var b = account(usage(40, 40, weeklyReset: 86_400))
        let expected = [a.id, b.id]
        a.lastUsedAt = now.addingTimeInterval(-3600)
        b.lastUsedAt = now
        a.usage?.fiveHour?.utilization = 100
        a.usage?.sevenDay?.utilization = 95
        b.usage?.fiveHour?.utilization = 0
        XCTAssertEqual(AccountReadiness.orderedAccounts(accounts: [a, b], now: now).map(\.id), expected)
        XCTAssertEqual(AccountReadiness.recommendation(accounts: [a, b], now: now), b.id)
    }
}
