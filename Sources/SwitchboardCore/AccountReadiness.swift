import Foundation

/// General quota readiness and weekly-expiry priority. Percentages are not task budgets across plans.
public struct AccountReadiness: Equatable, Sendable {
    public enum Status: Sendable { case ready, limited, exhausted, stale, unknown }
    public let status: Status
    public let remaining: Double?
    public let limitingWindow: String?
    public let resetAt: Date?
    public let windowIDs: Set<String>

    public init(usage: UsageSnapshot?, failed: Bool = false, now: Date = Date()) {
        let windows: [(String, UsageWindow)] = [
            usage?.fiveHour.map { ("5h", $0) }, usage?.sevenDay.map { ("Weekly", $0) },
            usage?.billingPeriod.map { ("Billing-period", $0) }
        ].compactMap { $0 }
        windowIDs = Set(windows.map(\.0))
        let tightest = windows.min { $0.1.fraction > $1.1.fraction }
        remaining = tightest.map { (1 - $0.1.fraction) * 100 }
        limitingWindow = tightest?.0
        resetAt = tightest?.1.resetsAt
        guard let usage else { status = .unknown; return }
        guard !failed, now.timeIntervalSince(usage.fetchedAt) <= 600,
              usage.fetchedAt.timeIntervalSince(now) <= 60,
              !windows.contains(where: { $0.1.resetsAt.map { $0 <= now } ?? false }) else {
            status = .stale; return
        }
        guard let remaining else { status = .unknown; return }
        status = remaining <= 0 ? .exhausted : remaining <= 10 ? .limited : .ready
    }

    public static func recommendation(accounts: [SavedAccount], failedIDs: Set<UUID> = [],
                                      now: Date = Date()) -> UUID? {
        let candidates = accounts.enumerated().compactMap { index, account -> (id: UUID, deadline: Date, remaining: Double, index: Int)? in
            let readiness = AccountReadiness(usage: account.usage, failed: failedIDs.contains(account.id), now: now)
            guard readiness.status == .ready || readiness.status == .limited,
                  let deadline = account.usage?.deadlineWindow?.resetsAt, deadline > now,
                  let remaining = readiness.remaining else { return nil }
            return (account.id, deadline, remaining, index)
        }
        // Use the allowance that expires first. A missing five-hour window does not
        // invalidate a reported weekly deadline; an unknown weekly deadline cannot rank.
        return candidates.sorted {
            if $0.deadline != $1.deadline { return $0.deadline < $1.deadline }
            if $0.remaining != $1.remaining { return $0.remaining > $1.remaining }
            return $0.index < $1.index
        }.first?.id
    }

    /// Display deadline order stays independent of usage, freshness, and account switching.
    public static func orderedAccounts(accounts: [SavedAccount], now: Date = Date()) -> [SavedAccount] {
        let rows = accounts.enumerated().map { index, account in
            (account: account, deadline: account.usage?.deadlineWindow?.resetsAt.flatMap { $0 > now ? $0 : nil }, index: index)
        }
        return rows.sorted {
            if let left = $0.deadline, let right = $1.deadline {
                if left != right { return left < right }
            } else if $0.deadline != nil {
                return true
            } else if $1.deadline != nil {
                return false
            }
            return $0.index < $1.index
        }.map(\.account)
    }
}
