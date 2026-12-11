import Combine
import SwiftUI
import SwitchboardCore

/// Every provider remains live in the same dashboard. Each account action keeps its
/// owning provider model, so it cannot accidentally target another provider's login.
@MainActor final class DashboardModel: ObservableObject {
    /// One model per provider, in display order.
    let providers: [AppModel]
    let updates: DesktopUpdates
    private var subscriptions = Set<AnyCancellable>()
    private var refreshTask: Task<Void, Never>?
    private var autoRefreshTask: Task<Void, Never>?
    @Published private(set) var nextRefreshAt: Date?
    private var stopping = false
    @Published private var refreshingAll = false

    init(demo: Bool = false, empty: Bool = false, previewState: UIPreviewState? = nil,
         previewProvider: SubscriptionProvider? = nil) {
        let preview = demo || empty || previewState != nil || previewProvider != nil
        let state = previewState ?? (empty ? .empty : .accounts)
        updates = DesktopUpdates(demo: preview)
        // A single-provider preview shows the requested state for that provider and the default
        // fixture for the others.
        providers = SubscriptionProvider.allCases.map { provider in
            AppModel(demo: preview,
                     previewState: preview ? (previewProvider == nil || previewProvider == provider ? state : .accounts) : nil,
                     provider: provider)
        }
        for model in providers {
            model.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &subscriptions)
        }
    }

    func model(for provider: SubscriptionProvider) -> AppModel {
        providers.first { $0.provider == provider } ?? providers[0]
    }
    var claude: AppModel { model(for: .claude) }
    var chatGPT: AppModel { model(for: .chatGPT) }
    var isDemo: Bool { providers.allSatisfy(\.isDemo) }
    var isCredentialFreePreview: Bool { providers.allSatisfy(\.isCredentialFreePreview) }
    var accountCount: Int { providers.reduce(0) { $0 + $1.accounts.count } }
    var isBusy: Bool { providers.contains(where: \.isBusy) }
    var isLoading: Bool { providers.contains(where: \.isLoading) }
    var isRefreshing: Bool { refreshingAll || providers.contains(where: \.isRefreshing) }
    var loginInProgress: Bool { providers.contains(where: \.loginInProgress) }
    var isBlocked: Bool { isBusy || isLoading || isRefreshing || loginInProgress }

    func startAutoRefresh() {
        guard !isDemo, !stopping, autoRefreshTask == nil else { return }
        nextRefreshAt = Date().addingTimeInterval(300)
        autoRefreshTask = Task { [weak self] in
            let clock = ContinuousClock()
            var nextTick = clock.now.advanced(by: .seconds(300))
            while !Task.isCancelled {
                do { try await clock.sleep(until: nextTick) }
                catch { return }
                guard let self, !self.stopping else { return }
                // A sign-in or switch owns the login until it finishes. Skip this tick.
                if !self.isBlocked { await self.refresh() }
                nextTick = nextTick.advanced(by: .seconds(300))
                // After sleep or an unusually long check, resume without a catch-up burst.
                if nextTick <= clock.now { nextTick = clock.now.advanced(by: .seconds(300)) }
                let delay = clock.now.duration(to: nextTick).components
                self.nextRefreshAt = Date().addingTimeInterval(Double(delay.seconds) + Double(delay.attoseconds) / 1e18)
            }
        }
    }

    func refresh() async {
        guard !stopping, !isBusy, !isRefreshing, !loginInProgress else { return }
        refreshingAll = true
        defer { refreshingAll = false }
        let task = Task { [providers] in
            // These engines use separate credential stores. One slow provider must
            // not delay another provider's account list or usage result.
            await withTaskGroup(of: Void.self) { group in
                for provider in providers { group.addTask { await provider.refresh() } }
            }
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    func shutdown() async {
        stopping = true
        updates.stop()
        autoRefreshTask?.cancel()
        refreshTask?.cancel()
        // Cancel the child models before awaiting the dashboard task: their
        // usage tasks own the CLI processes and must be allowed to reap them.
        await withTaskGroup(of: Void.self) { group in
            for provider in providers { group.addTask { await provider.shutdown() } }
        }
        await refreshTask?.value
        await autoRefreshTask?.value
        autoRefreshTask = nil
        nextRefreshAt = nil
    }
}
