import Foundation
import XCTest
@testable import SwitchboardCore

final class UsageAllowanceCalibrationTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_900_000_000)

    private func sample(_ fiveHour: Double, _ weekly: Double, minute: Double) -> UsageSnapshot {
        UsageSnapshot(fiveHour: .init(utilization: fiveHour, resetsAt: start.addingTimeInterval(5 * 60 * 60)),
            sevenDay: .init(utilization: weekly, resetsAt: start.addingTimeInterval(7 * 24 * 60 * 60)),
            fetchedAt: start.addingTimeInterval(minute * 60))
    }

    private func record(_ sample: UsageSnapshot, previous: UsageSnapshot?, plan: String = "synthetic-plan") -> UsageSnapshot {
        var updated = sample
        updated.allowanceCalibration = .updated(previous: previous, usage: sample, plan: plan)
        return updated
    }

    private func learned() -> UsageSnapshot {
        var saved: UsageSnapshot?
        for index in 0...4 {
            saved = record(sample(Double(index * 20), Double(index * 2), minute: Double(index * 5)), previous: saved)
        }
        return saved!
    }

    private func nextSession(_ fiveHour: Double, _ weekly: Double, minute: Double,
                             endsAtMinute: Double = 600) -> UsageSnapshot {
        var usage = sample(fiveHour, weekly, minute: minute)
        usage.fiveHour?.resetsAt = start.addingTimeInterval(endsAtMinute * 60)
        return usage
    }

    func testNaturalSessionRolloverRetainsEvidenceWithoutJoiningDeltasOrForgingItsTimestamp() throws {
        let previous = learned()
        let rolled = record(nextSession(0, 8, minute: 300), previous: previous)
        let estimate = try XCTUnwrap(rolled.allowanceCalibration?.estimate(at: rolled.fetchedAt))
        XCTAssertEqual(estimate.ratio, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(estimate.fiveHourDelta, 80)
        XCTAssertEqual(estimate.weeklyDelta, 8)
        XCTAssertEqual(estimate.intervalCount, 4)
        XCTAssertEqual(estimate.observedAt, previous.fetchedAt)
        var unchanged = rolled
        for minute in stride(from: 305, through: 325, by: 5) {
            unchanged = record(nextSession(0, 8, minute: Double(minute)), previous: unchanged)
        }
        let refreshed = try XCTUnwrap(unchanged.allowanceCalibration?.estimate(at: unchanged.fetchedAt))
        XCTAssertEqual(refreshed, estimate)
        XCTAssertEqual(unchanged.allowanceCalibration?.intervalCount, 4)
    }

    func testCappedSessionRetainsUncappedEvidenceThroughNaturalRolloverWithoutAddingDeltas() throws {
        let previous = learned()
        var capped = record(sample(100, 10, minute: 25), previous: previous)
        XCTAssertEqual(capped.allowanceCalibration?.intervalCount, 4)
        XCTAssertNil(capped.allowanceCalibration?.estimate(at: capped.fetchedAt))
        for minute in stride(from: 30, through: 295, by: 5) {
            capped = record(sample(100, 10, minute: Double(minute)), previous: capped)
            XCTAssertEqual(capped.allowanceCalibration?.intervalCount, 4)
            XCTAssertNil(capped.allowanceCalibration?.estimate(at: capped.fetchedAt))
        }
        var rolled = record(nextSession(0, 10, minute: 300), previous: capped)
        let retained = try XCTUnwrap(rolled.allowanceCalibration?.estimate(at: rolled.fetchedAt))
        XCTAssertEqual(retained.ratio, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(retained.intervalCount, 4)
        XCTAssertEqual(retained.fiveHourDelta, 80)
        XCTAssertEqual(retained.weeklyDelta, 8)
        XCTAssertEqual(retained.observedAt, previous.fetchedAt)
        for index in 1...4 {
            rolled = record(nextSession(Double(index * 10), Double(10 + index), minute: Double(300 + index * 5)),
                            previous: rolled)
        }
        let combined = try XCTUnwrap(rolled.allowanceCalibration?.estimate(at: rolled.fetchedAt))
        XCTAssertEqual(combined.intervalCount, 8)
        XCTAssertEqual(combined.fiveHourDelta, 120)
        XCTAssertEqual(combined.weeklyDelta, 12)
    }

    func testCappedWeeklyCounterCannotCreateOrDisplayAnEstimate() throws {
        let initial = record(sample(40, 100, minute: 0), previous: nil)
        XCTAssertEqual(initial.allowanceCalibration?.intervalCount, 0)
        XCTAssertNil(initial.allowanceCalibration?.estimate(at: initial.fetchedAt))

        let previous = learned()
        let bothCapped = record(sample(100, 100, minute: 25), previous: previous)
        XCTAssertEqual(bothCapped.allowanceCalibration?.intervalCount, 4)
        XCTAssertNil(bothCapped.allowanceCalibration?.estimate(at: bothCapped.fetchedAt))
        let rolled = record(nextSession(0, 100, minute: 300), previous: bothCapped)
        XCTAssertEqual(rolled.allowanceCalibration?.intervalCount, 4)
        XCTAssertNil(rolled.allowanceCalibration?.estimate(at: rolled.fetchedAt))
        var newWeek = nextSession(0, 0, minute: 305)
        newWeek.sevenDay?.resetsAt?.addTimeInterval(7 * 24 * 60 * 60)
        XCTAssertEqual(record(newWeek, previous: rolled).allowanceCalibration?.intervalCount, 0)
    }

    func testCappedCountersRetainOnlyEvidenceThatTheirOneSidedBoundsDoNotContradict() {
        let previous = learned()
        // A five-hour cap can conceal more than twenty points of usage, so twelve weekly
        // points are compatible with the old ratio. This censored change is not new evidence.
        let concealed = record(sample(100, 20, minute: 25), previous: previous)
        XCTAssertEqual(concealed.allowanceCalibration?.intervalCount, 4)
        XCTAssertNil(concealed.allowanceCalibration?.estimate(at: concealed.fetchedAt))
        for values in [(100.0, 8.0), (90.0, 100.0)] {
            let contradicted = record(sample(values.0, values.1, minute: 25), previous: previous)
            XCTAssertEqual(contradicted.allowanceCalibration?.intervalCount, 0)
            XCTAssertNil(contradicted.allowanceCalibration?.estimate(at: contradicted.fetchedAt))
        }
        let decreased = record(sample(95, 10, minute: 30),
                               previous: record(sample(100, 10, minute: 25), previous: previous))
        XCTAssertEqual(decreased.allowanceCalibration?.intervalCount, 0)
        let changedPlan = record(sample(100, 10, minute: 25), previous: previous, plan: "changed-plan")
        XCTAssertEqual(changedPlan.allowanceCalibration?.intervalCount, 0)
        var withReset = previous
        withReset.manualResets = ManualResetSummary(availableCount: 1)
        var capped = sample(100, 10, minute: 25)
        capped.manualResets = ManualResetSummary(availableCount: 0)
        XCTAssertEqual(record(capped, previous: withReset).allowanceCalibration?.intervalCount, 0)
    }

    func testSmallNewSessionEvidenceCannotSuppressQualifiedOlderEvidenceAndMatureEvidenceUpdatesIt() throws {
        let previous = learned()
        var saved = record(nextSession(0, 8, minute: 300), previous: previous)
        saved = record(nextSession(10, 9, minute: 305), previous: saved)
        let early = try XCTUnwrap(saved.allowanceCalibration?.estimate(at: saved.fetchedAt))
        XCTAssertEqual(early.intervalCount, 4)
        XCTAssertEqual(early.observedAt, previous.fetchedAt)
        for index in 2...4 {
            saved = record(nextSession(Double(index * 10), Double(8 + index), minute: Double(300 + index * 5)), previous: saved)
        }
        let combined = try XCTUnwrap(saved.allowanceCalibration?.estimate(at: saved.fetchedAt))
        XCTAssertEqual(combined.intervalCount, 8)
        XCTAssertEqual(combined.fiveHourDelta, 120)
        XCTAssertEqual(combined.weeklyDelta, 12)
        XCTAssertEqual(combined.lowerBound, 10.0 / 122, accuracy: 0.000_001)
        XCTAssertEqual(combined.upperBound, 14.0 / 118, accuracy: 0.000_001)
        XCTAssertEqual(combined.observedAt, saved.fetchedAt)
    }

    func testFreshReadsDoNotMakeOldEvidenceYoungerThanTwentyFourHours() throws {
        let previous = learned()
        let rolled = record(nextSession(0, 8, minute: 1_459, endsAtMinute: 1_759), previous: previous)
        let calibration = try XCTUnwrap(rolled.allowanceCalibration)
        XCTAssertNotNil(calibration.estimate(at: rolled.fetchedAt))
        XCTAssertNil(calibration.estimate(at: rolled.fetchedAt.addingTimeInterval(2 * 60)))
        let refreshed = record(nextSession(0, 8, minute: 1_461, endsAtMinute: 1_759), previous: rolled)
        XCTAssertEqual(refreshed.allowanceCalibration?.intervalCount, 0)
        XCTAssertNil(refreshed.allowanceCalibration?.estimate(at: refreshed.fetchedAt))
    }

    func testRolloverCannotRetainEvidenceWhenWeeklyCounterDeadlineOrResetInventoryChanges() {
        var previous = learned()
        var newWeek = nextSession(0, 0, minute: 300)
        newWeek.sevenDay?.resetsAt?.addTimeInterval(7 * 24 * 60 * 60)
        XCTAssertEqual(record(newWeek, previous: previous).allowanceCalibration?.intervalCount, 0)
        previous.manualResets = ManualResetSummary(availableCount: 1)
        var spent = nextSession(0, 8, minute: 300)
        spent.manualResets = ManualResetSummary(availableCount: 0)
        XCTAssertEqual(record(spent, previous: previous).allowanceCalibration?.intervalCount, 0)
        let inconsistent = record(nextSession(10, 18, minute: 305),
            previous: record(nextSession(0, 8, minute: 300), previous: learned()))
        XCTAssertEqual(inconsistent.allowanceCalibration?.intervalCount, 0)
    }

    func testOneObservationOrOneIntervalCannotEstablishCapacityRatio() {
        let first = record(sample(20, 2, minute: 0), previous: nil)
        XCTAssertNil(first.allowanceCalibration?.estimate(at: first.fetchedAt))
        let second = record(sample(40, 4, minute: 5), previous: first)
        XCTAssertEqual(second.allowanceCalibration?.intervalCount, 1)
        XCTAssertNil(second.allowanceCalibration?.estimate(at: second.fetchedAt))
    }

    func testConsistentIndependentIntervalsYieldObservedRatioAndRoundingBounds() throws {
        let saved = learned()
        let estimate = try XCTUnwrap(saved.allowanceCalibration?.estimate(at: saved.fetchedAt))
        XCTAssertEqual(estimate.ratio, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(estimate.lowerBound, 7.0 / 81, accuracy: 0.000_001)
        XCTAssertEqual(estimate.upperBound, 9.0 / 79, accuracy: 0.000_001)
        XCTAssertEqual(estimate.intervalCount, 4)
        XCTAssertEqual(estimate.fiveHourDelta, 80)
        XCTAssertEqual(estimate.weeklyDelta, 8)
        XCTAssertEqual(estimate.observedAt, saved.fetchedAt)
    }

    func testTinyRefreshDeltasAccumulateIntoIndependentIntervals() throws {
        var saved: UsageSnapshot?
        for index in 0...80 {
            saved = record(sample(Double(index), Double(index) / 10, minute: Double(index)), previous: saved)
        }
        let value = try XCTUnwrap(saved)
        let estimate = try XCTUnwrap(value.allowanceCalibration?.estimate(at: value.fetchedAt))
        XCTAssertEqual(estimate.ratio, 0.1, accuracy: 0.000_001)
        XCTAssertEqual(estimate.intervalCount, 8)
        XCTAssertEqual(estimate.fiveHourDelta, 80)
    }

    func testAFlatCounterOrInsufficientRoundingEvidenceRemainsUnknown() {
        for weeklySlope in [0, 0.03, 0.05] {
            var saved: UsageSnapshot?
            for index in 0...4 {
                let fiveHour = Double(index * 20)
                saved = record(sample(fiveHour, fiveHour * weeklySlope, minute: Double(index * 5)), previous: saved)
            }
            XCTAssertNil(saved?.allowanceCalibration?.estimate(at: saved!.fetchedAt))
        }
        var saved: UsageSnapshot?
        for index in 0...3 {
            saved = record(sample(Double(index * 10), Double(index * 3), minute: Double(index * 5)), previous: saved)
        }
        XCTAssertEqual(saved?.allowanceCalibration?.intervalCount, 3)
        XCTAssertNil(saved?.allowanceCalibration?.estimate(at: saved!.fetchedAt))
    }

    func testRoundedIntervalsCanRemainConsistentWithoutPretendingTheirPointRatiosAreExact() throws {
        var saved: UsageSnapshot?
        for (index, values) in [(0, (0.0, 0.0)), (1, (20.0, 3.0)), (2, (40.0, 7.0)), (3, (60.0, 10.0))] {
            saved = record(sample(values.0, values.1, minute: Double(index * 5)), previous: saved)
        }
        let estimate = try XCTUnwrap(saved?.allowanceCalibration?.estimate(at: saved!.fetchedAt))
        XCTAssertEqual(estimate.intervalCount, 3)
        XCTAssertEqual(estimate.ratio, 1.0 / 6, accuracy: 0.000_001)
        XCTAssertLessThan(estimate.lowerBound, estimate.ratio)
        XCTAssertGreaterThan(estimate.upperBound, estimate.ratio)
    }

    func testInconsistentLargeOrSmallIntervalsImmediatelyDiscardAnEstimate() {
        let previous = learned()
        for values in [(90.0, 18.0), (80.5, 10.0), (95.0, 8.0)] {
            let value = record(sample(values.0, values.1, minute: 25), previous: previous)
            XCTAssertEqual(value.allowanceCalibration?.intervalCount, 0)
            XCTAssertNil(value.allowanceCalibration?.estimate(at: value.fetchedAt))
        }
    }

    func testChangedPlanOrEitherWindowRestartsLearning() {
        let previous = learned()
        let next = sample(85, 8.5, minute: 25)
        let changedPlan = record(next, previous: previous, plan: "changed-plan")
        XCTAssertEqual(changedPlan.allowanceCalibration?.intervalCount, 0)
        for changeFiveHour in [true, false] {
            var changed = next
            if changeFiveHour { changed.fiveHour?.resetsAt?.addTimeInterval(5 * 60 * 60) }
            else { changed.sevenDay?.resetsAt?.addTimeInterval(7 * 24 * 60 * 60) }
            let result = record(changed, previous: previous)
            XCTAssertEqual(result.allowanceCalibration?.intervalCount, 0)
            XCTAssertNil(result.allowanceCalibration?.estimate(at: result.fetchedAt))
        }
    }

    func testMissingOrElapsedWindowNeverProducesCalibration() {
        let previous = learned()
        var variants: [UsageSnapshot] = []
        var missingFiveHour = sample(85, 8.5, minute: 25); missingFiveHour.fiveHour = nil; variants.append(missingFiveHour)
        var missingWeek = sample(85, 8.5, minute: 25); missingWeek.sevenDay = nil; variants.append(missingWeek)
        var missingFiveReset = sample(85, 8.5, minute: 25); missingFiveReset.fiveHour?.resetsAt = nil; variants.append(missingFiveReset)
        var missingWeekReset = sample(85, 8.5, minute: 25); missingWeekReset.sevenDay?.resetsAt = nil; variants.append(missingWeekReset)
        var elapsedFiveReset = sample(85, 8.5, minute: 25); elapsedFiveReset.fiveHour?.resetsAt = elapsedFiveReset.fetchedAt; variants.append(elapsedFiveReset)
        var elapsedWeekReset = sample(85, 8.5, minute: 25); elapsedWeekReset.sevenDay?.resetsAt = elapsedWeekReset.fetchedAt; variants.append(elapsedWeekReset)
        for sample in variants { XCTAssertNil(record(sample, previous: previous).allowanceCalibration) }
    }

    func testNonfiniteOrOutOfRangeValuesNeverProduceCalibration() {
        let previous = learned()
        for invalid in [-1, 101, Double.nan, .infinity, -.infinity] {
            XCTAssertNil(record(sample(invalid, 8.5, minute: 25), previous: previous).allowanceCalibration)
            XCTAssertNil(record(sample(85, invalid, minute: 25), previous: previous).allowanceCalibration)
        }
    }

    func testDecreasesUnorderedReadsOrLongObservationGapRestartLearning() {
        let previous = learned()
        for sample in [sample(75, 8.5, minute: 25), sample(85, 7, minute: 25),
                       sample(85, 8.5, minute: 20), sample(85, 8.5, minute: 15), sample(85, 8.5, minute: 51)] {
            let result = record(sample, previous: previous)
            XCTAssertEqual(result.allowanceCalibration?.intervalCount, 0)
            XCTAssertNil(result.allowanceCalibration?.estimate(at: result.fetchedAt))
        }
    }

    func testSpentManualResetInvalidatesEvenWhenCountersHaveNotYetDecreased() throws {
        var previous = learned()
        previous.manualResets = ManualResetSummary(availableCount: 2)
        var next = sample(85, 8.5, minute: 25)
        next.manualResets = ManualResetSummary(availableCount: 1)
        XCTAssertEqual(record(next, previous: previous).allowanceCalibration?.intervalCount, 0)

        previous.manualResets = nil
        previous.claudeResetSnapshot = try ClaudeResetSnapshot.parse(["eligible": true, "grants": [
            ["id": "synthetic-grant", "resets_left": 1, "clears": ["five_hour", "seven_day"]]
        ]])
        next.manualResets = nil
        next.claudeResetSnapshot = try ClaudeResetSnapshot.parse(["eligible": true, "grants": []])
        XCTAssertEqual(record(next, previous: previous).allowanceCalibration?.intervalCount, 0)
    }

    func testEstimateExpiresWithObservationAgeAndWindowBoundary() throws {
        let saved = learned()
        let calibration = try XCTUnwrap(saved.allowanceCalibration)
        XCTAssertNotNil(calibration.estimate(at: saved.fetchedAt.addingTimeInterval(10 * 60)))
        XCTAssertNil(calibration.estimate(at: saved.fetchedAt.addingTimeInterval(10 * 60 + 1)))
        XCTAssertNil(calibration.estimate(at: saved.fetchedAt.addingTimeInterval(-1)))
        XCTAssertNil(calibration.estimate(at: try XCTUnwrap(saved.fiveHour?.resetsAt)))
    }

    func testStoredCalibrationRoundTripsAndContinuesWithoutAcceptingIncomingEvidence() throws {
        let saved = learned()
        let reopened = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(saved))
        XCTAssertEqual(reopened, saved)
        var next = sample(90, 9, minute: 25)
        next.allowanceCalibration = record(sample(0, 0, minute: 25), previous: nil, plan: "unrelated").allowanceCalibration
        let continued = record(next, previous: reopened)
        let estimate = try XCTUnwrap(continued.allowanceCalibration?.estimate(at: continued.fetchedAt))
        XCTAssertEqual(estimate.intervalCount, 5)
        XCTAssertEqual(estimate.ratio, 0.1, accuracy: 0.000_001)
    }

    func testExistingSnapshotWithoutEvidenceStaysUnknownInsteadOfDerivingFromItsPercentages() throws {
        let raw = sample(80, 8, minute: 20)
        let decoded = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(raw))
        XCTAssertNil(decoded.allowanceCalibration)
        let next = record(sample(90, 9, minute: 25), previous: decoded)
        XCTAssertEqual(next.allowanceCalibration?.intervalCount, 0)
        XCTAssertNil(next.allowanceCalibration?.estimate(at: next.fetchedAt))
    }

    func testBothRepositoriesPersistAccountSpecificEvidenceUsingOnlyMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("UsageCalibrationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = MemorySecretStore()
        secrets.beforeRead = { _ in XCTFail("Usage evidence storage must not read credentials.") }
        secrets.beforeWrite = { _ in XCTFail("Usage evidence storage must not write credentials.") }
        let selected = SavedAccount(label: "Synthetic", email: "synthetic@example.test", accountUUID: "synthetic-a",
            organizationUUID: "synthetic-org", plan: "pro")
        let other = SavedAccount(label: "Other", email: "other@example.test", accountUUID: "synthetic-b",
            organizationUUID: "synthetic-org", plan: "pro")
        // Only Claude and Codex learn a five-hour scale. Other providers report independent windows.
        for provider in [SubscriptionProvider.claude, .chatGPT] {
            let directory = root.appendingPathComponent(provider.rawValue)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try privateWrite(JSONEncoder().encode([selected, other]), to: directory.appendingPathComponent("accounts.json"))
            let update: (UsageSnapshot) throws -> Void
            let read: () throws -> [SavedAccount]
            switch provider {
            case .claude:
                let repository = AccountRepository(directory: directory, secrets: secrets,
                    installation: .isolated(at: root.appendingPathComponent("unused-claude")))
                update = { usage in try repository.withLock { try repository.updateUsage(selected.id, usage: usage) } }
                read = { try AccountRepository(directory: directory, secrets: secrets,
                    installation: repository.live.installation).accounts() }
            case .chatGPT:
                let repository = CodexAccountRepository(directory: directory, secrets: secrets,
                    installation: .isolated(at: root.appendingPathComponent("unused-codex")))
                update = { usage in try repository.withLock { try repository.updateUsage(selected.id, usage: usage) } }
                read = { try CodexAccountRepository(directory: directory, secrets: secrets,
                    installation: repository.live.installation).accounts() }
            default:
                preconditionFailure("Calibration is limited to providers with a combined five-hour meter.")
            }
            for index in 0...4 { try update(sample(Double(index * 20), Double(index * 2), minute: Double(index * 5))) }
            let accounts = try read()
            let usage = try XCTUnwrap(accounts.first?.usage)
            XCTAssertNotNil(usage.allowanceCalibration?.estimate(at: usage.fetchedAt))
            XCTAssertEqual(accounts.last, other)
            var changedPlan = sample(85, 8.5, minute: 25)
            changedPlan.reportedPlan = "changed-synthetic-plan"
            try update(changedPlan)
            XCTAssertEqual(try read().first?.usage?.allowanceCalibration?.intervalCount, 0)
        }
        XCTAssertTrue(secrets.values.isEmpty)
    }
}
