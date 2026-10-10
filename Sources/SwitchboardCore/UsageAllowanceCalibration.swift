import Foundation

/// An observed relationship between the two general usage counters, not a provider quota.
/// Bounds cover percentage rounding only. They do not cover changes in workload or accounting.
public struct UsageAllowanceEstimate: Equatable, Sendable {
    public let ratio: Double
    public let lowerBound: Double
    public let upperBound: Double
    public let intervalCount: Int
    public let fiveHourDelta: Double
    public let weeklyDelta: Double
    public let observedAt: Date
}

/// Learns from sizeable increases within session windows that share one weekly deadline and plan.
/// Separate percentages cannot establish a capacity ratio from one observation.
public struct UsageAllowanceCalibration: Codable, Equatable, Sendable {
    private struct Observation: Codable, Equatable, Sendable {
        var at: Date
        var fiveHour: Double
        var weekly: Double

        var isValid: Bool {
            at.timeIntervalSinceReferenceDate.isFinite && fiveHour.isFinite && weekly.isFinite
                && (0...100).contains(fiveHour) && (0...100).contains(weekly)
        }

        var isUncapped: Bool { fiveHour < 100 && weekly < 100 }
    }

    private struct RatioBounds: Codable, Equatable, Sendable {
        var lower: Double
        var upper: Double

        func intersection(_ other: Self) -> Self? {
            let lower = max(self.lower, other.lower), upper = min(self.upper, other.upper)
            return lower <= upper ? Self(lower: lower, upper: upper) : nil
        }

        var isValid: Bool { lower.isFinite && upper.isFinite && lower >= 0 && lower <= upper }
    }

    private struct EvidenceSegment: Codable, Equatable, Sendable {
        var sessionEndsAt: Date
        var first: Observation
        var end: Observation
        var intervalCount: Int
        var consistentBounds: RatioBounds

        var fiveHourDelta: Double { end.fiveHour - first.fiveHour }
        var weeklyDelta: Double { end.weekly - first.weekly }
        var isValid: Bool {
            first.isValid && end.isValid && first.isUncapped && end.isUncapped
                && first.at < end.at && end.at < sessionEndsAt
                && sessionEndsAt.timeIntervalSinceReferenceDate.isFinite && fiveHourDelta >= 10 && weeklyDelta >= 1
                && (1...100).contains(intervalCount) && consistentBounds.isValid
        }
    }

    private var plan: String
    private var fiveHourResetsAt: Date
    private var weeklyResetsAt: Date
    private var first: Observation
    private var intervalAnchor: Observation
    private var last: Observation
    private var evidence: [EvidenceSegment]

    public var intervalCount: Int { evidence.reduce(0) { $0 + $1.intervalCount } }

    /// Records a successful general-usage read. Incoming calibration fields are never trusted.
    public static func updated(previous: UsageSnapshot?, usage: UsageSnapshot, plan: String) -> Self? {
        guard let fiveHour = usage.fiveHour, let weekly = usage.sevenDay,
              let fiveHourEnd = fiveHour.resetsAt, let weeklyEnd = weekly.resetsAt,
              fiveHourEnd.timeIntervalSinceReferenceDate.isFinite,
              weeklyEnd.timeIntervalSinceReferenceDate.isFinite,
              fiveHourEnd > usage.fetchedAt, weeklyEnd > usage.fetchedAt else { return nil }
        let observation = Observation(at: usage.fetchedAt, fiveHour: fiveHour.utilization, weekly: weekly.utilization)
        let plan = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        guard observation.isValid, !plan.isEmpty else { return nil }
        let seed = Self(plan: plan, fiveHourResetsAt: fiveHourEnd, weeklyResetsAt: weeklyEnd,
                        first: observation, intervalAnchor: observation, last: observation, evidence: [])
        guard var current = previous?.allowanceCalibration,
              current.plan == plan, current.weeklyResetsAt == weeklyEnd, current.isValid,
              observation.at > current.last.at, observation.weekly >= current.last.weekly,
              !spentReset(previous: previous, usage: usage) else { return seed }

        current.evidence.removeAll { observation.at.timeIntervalSince($0.end.at) > 24 * 60 * 60 }
        if current.fiveHourResetsAt != fiveHourEnd {
            // A natural rollover advances an already elapsed deadline. Never join usage deltas
            // across that reset; retained segments keep their actual source timestamps.
            guard observation.at >= current.fiveHourResetsAt, fiveHourEnd > current.fiveHourResetsAt,
                  observation.at.timeIntervalSince(current.last.at) <= 24 * 60 * 60 else { return seed }
            current.fiveHourResetsAt = fiveHourEnd
            current.first = observation
            current.intervalAnchor = observation
            current.last = observation
            return current
        }
        guard observation.at.timeIntervalSince(current.last.at) <= 30 * 60,
              observation.fiveHour >= current.last.fiveHour else { return seed }
        current.last = observation
        let fiveHourDelta = observation.fiveHour - current.intervalAnchor.fiveHour
        let weeklyDelta = observation.weekly - current.intervalAnchor.weekly
        let bounds = observationBounds(fiveHourDelta: fiveHourDelta, weeklyDelta: weeklyDelta,
                                       observation: observation)
        if let consistent = current.consistentBounds, consistent.intersection(bounds) == nil {
            // An incomplete interval can already contradict previously learned costs.
            return seed
        }
        if !observation.isUncapped {
            // A 100% counter can hide further consumption. Keep earlier uncapped evidence,
            // but never join a later interval to this censored endpoint or renew its evidence age.
            current.first = observation
            current.intervalAnchor = observation
            return current
        }
        guard fiveHourDelta >= 10, weeklyDelta >= 1 else { return current }

        let index = current.evidence.firstIndex { $0.sessionEndsAt == fiveHourEnd }
        let previousBounds = index.map { current.evidence[$0].consistentBounds }
        let aggregate = roundingBounds(fiveHourDelta: observation.fiveHour - current.first.fiveHour,
                                       weeklyDelta: observation.weekly - current.first.weekly)
        guard let consistent = (previousBounds?.intersection(bounds) ?? bounds).intersection(aggregate) else { return seed }
        let segment = EvidenceSegment(sessionEndsAt: fiveHourEnd, first: current.first, end: observation,
            intervalCount: (index.map { current.evidence[$0].intervalCount } ?? 0) + 1, consistentBounds: consistent)
        if let index { current.evidence[index] = segment }
        else { current.evidence.append(segment) }
        current.intervalAnchor = observation
        guard current.consistentBounds != nil else { return seed }
        return current
    }

    /// Returns no estimate for stale reads, old evidence, or an expired current quota window.
    public func estimate(at now: Date = Date()) -> UsageAllowanceEstimate? {
        guard now.timeIntervalSinceReferenceDate.isFinite, isValid,
              last.isUncapped,
              now >= last.at, now.timeIntervalSince(last.at) <= 10 * 60,
              now < fiveHourResetsAt, now < weeklyResetsAt else { return nil }
        let recent = evidence.filter { now.timeIntervalSince($0.end.at) <= 24 * 60 * 60 }
        guard let consistent = Self.commonBounds(recent) else { return nil }
        // A new session's first small interval has another rounding unit. It must not erase a
        // qualified older estimate merely by making the combined bound wider. All recent segments
        // must agree, but only a qualifying subset contributes evidence and its source timestamp.
        var selected: [EvidenceSegment] = [], best: UsageAllowanceEstimate?
        for segment in recent.sorted(by: {
            $0.weeklyDelta == $1.weeklyDelta ? $0.end.at > $1.end.at : $0.weeklyDelta > $1.weeklyDelta
        }) {
            selected.append(segment)
            if let candidate = Self.estimate(selected, consistent: consistent),
               best == nil || candidate.observedAt > best!.observedAt
                    || (candidate.observedAt == best!.observedAt && candidate.fiveHourDelta > best!.fiveHourDelta) {
                best = candidate
            }
        }
        return best
    }

    private static func estimate(_ segments: [EvidenceSegment], consistent: RatioBounds) -> UsageAllowanceEstimate? {
        let count = segments.reduce(0) { $0 + $1.intervalCount }
        let fiveHourDelta = segments.reduce(0.0) { $0 + $1.fiveHourDelta }
        let weeklyDelta = segments.reduce(0.0) { $0 + $1.weeklyDelta }
        guard count >= 3, fiveHourDelta >= 40, weeklyDelta >= 6 else { return nil }
        let ratio = weeklyDelta / fiveHourDelta
        // Adjacent deltas telescope within each session. Every independently anchored session
        // contributes its own ±1 endpoint rounding unit; extra windows do not create precision.
        let bounds = Self.roundingBounds(fiveHourDelta: fiveHourDelta, weeklyDelta: weeklyDelta,
                                        units: Double(segments.count))
        guard ratio >= consistent.lower, ratio <= consistent.upper,
              ratio > 0, ratio.isFinite, bounds.upper.isFinite,
              max(ratio - bounds.lower, bounds.upper - ratio) / ratio <= 0.2,
              let observedAt = segments.map(\.end.at).max() else { return nil }
        return UsageAllowanceEstimate(ratio: ratio, lowerBound: bounds.lower, upperBound: bounds.upper,
            intervalCount: count, fiveHourDelta: fiveHourDelta, weeklyDelta: weeklyDelta, observedAt: observedAt)
    }

    private var consistentBounds: RatioBounds? { Self.commonBounds(evidence) }

    private static func commonBounds(_ segments: [EvidenceSegment]) -> RatioBounds? {
        guard var bounds = segments.first?.consistentBounds else { return nil }
        for segment in segments.dropFirst() {
            guard let intersection = bounds.intersection(segment.consistentBounds) else { return nil }
            bounds = intersection
        }
        return bounds
    }

    private var isValid: Bool {
        guard first.isValid, intervalAnchor.isValid, last.isValid,
              fiveHourResetsAt.timeIntervalSinceReferenceDate.isFinite,
              weeklyResetsAt.timeIntervalSinceReferenceDate.isFinite,
              first.at <= intervalAnchor.at, intervalAnchor.at <= last.at,
              first.fiveHour <= intervalAnchor.fiveHour, intervalAnchor.fiveHour <= last.fiveHour,
              first.weekly <= intervalAnchor.weekly, intervalAnchor.weekly <= last.weekly,
              last.at < fiveHourResetsAt, last.at < weeklyResetsAt, evidence.count <= 10,
              evidence.allSatisfy({ $0.isValid && $0.end.at <= last.at && $0.end.weekly <= last.weekly
                  && $0.sessionEndsAt <= fiveHourResetsAt }),
              Set(evidence.map(\.sessionEndsAt)).count == evidence.count else { return false }
        return evidence.isEmpty || consistentBounds != nil
    }

    private static func roundingBounds(fiveHourDelta: Double, weeklyDelta: Double, units: Double = 1) -> RatioBounds {
        RatioBounds(lower: max(0, weeklyDelta - units) / (fiveHourDelta + units),
                    upper: fiveHourDelta > units ? (weeklyDelta + units) / (fiveHourDelta - units) : .infinity)
    }

    private static func observationBounds(fiveHourDelta: Double, weeklyDelta: Double,
                                          observation: Observation) -> RatioBounds {
        let rounded = roundingBounds(fiveHourDelta: fiveHourDelta, weeklyDelta: weeklyDelta)
        // Censoring leaves only one side of a delta bound: five-hour saturation removes the
        // ratio's lower bound; weekly saturation removes its upper bound. Both give no bound.
        return RatioBounds(lower: observation.fiveHour == 100 ? 0 : rounded.lower,
                           upper: observation.weekly == 100 ? .infinity : rounded.upper)
    }

    private static func spentReset(previous: UsageSnapshot?, usage: UsageSnapshot) -> Bool {
        if let before = previous?.manualResets?.availableCount, let after = usage.manualResets?.availableCount,
           after < before { return true }
        if let before = previous?.claudeResetSnapshot, let after = usage.claudeResetSnapshot,
           after.confirmsGrantInventory, before.confirmsGrantInventory,
           after.grants.reduce(0.0, { $0 + Double($1.resetsLeft) }) < before.grants.reduce(0.0, { $0 + Double($1.resetsLeft) }) {
            return true
        }
        return false
    }
}
