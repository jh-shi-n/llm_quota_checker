import Foundation
import os
import XCTest
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure
@testable import QuotaUI

@MainActor
final class OfflineDisplayTests: XCTestCase {
    func testRegisteredOfflinePreviewDoesNotAuthorizeAccountOrPing() async throws {
        for provider in [ProviderID.claude, .antigravity] {
            let f = Fixture(provider)
            defer { f.cleanup() }
            let file = AppConfigurationFile(fileURL: f.root.appendingPathComponent("config.json"))
            let db = SQLiteQuotaSnapshotStore(database: AppDatabase(url: f.root.appendingPathComponent("app.sqlite")))
            let connection = Connection(folderPath: f.home.path, provider: provider)
            let slots = [Slot(index: 1, connection: connection), Slot(index: 2), Slot(index: 3), Slot(index: 4)]
            let settings = AppPreferencesPayload(accountPaths: slots.map(\.path), enabledAccountIDs: ["C1"],
                accountDisplayOrder: AccountConfig.stableAccountIDs, refreshIntervalMinutes: 5,
                resetReminderMinutes: 5, activityNotificationDurationSeconds: 3,
                showAccountLabels: false, launchAtLogin: false)
            try file.saveV3(settings: settings, history: InstallationHistory(hasRegisteredAccount: true),
                            removed: false, slots: slots)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: f.suite))
            func preferences() -> PreferencesStore {
                PreferencesStore(userDefaults: defaults, configurationFile: file, quotaStore: db)
            }
            let seed = preferences()
            let date = Date().addingTimeInterval(-600)
            let old = StoredQuota(usedPercent: 32, resetAt: date.addingTimeInterval(60),
                secondaryUsedPercent: 100, primaryWindowMinutes: 300, secondaryWindowMinutes: 10080,
                lastUpdated: date, email: "last@example.invalid", provider: provider)
            seed.updateQuotaSnapshot(for: f.home, snapshot: old)
            await seed.waitForCacheIO()
            XCTAssertNil(seed.cacheError)
            for first in [true, false] {
                let prefs = preferences()
                let store = AccountSnapshotStore(configs: prefs.accountConfigs, preferencesStore: prefs,
                    networkState: .pending) { _ in XCTFail("offline login"); return .loading(id: "C1") }
                if first { await store.waitForInitialCache() }
                XCTAssertNil(store.state(for: "C1")?.notchRemaining.short)
                store.setNetworkAvailable(false)
                await store.waitForInitialCache()
                let state = try XCTUnwrap(store.state(for: "C1"))
                XCTAssertNil(state.email)
                XCTAssertNil(state.verifiedLoginID)
                XCTAssertNil(state.primaryUsedPercent)
                XCTAssertNil(state.resetCredits)
                XCTAssertFalse(state.hasPingBalance)
                XCTAssertEqual(NotchQuotaPresentation(account: state).fiveHour, 68)
                XCTAssertEqual(QuotaDonutPresentation(account: state).ringPercent, 0)
                XCTAssertEqual(QuotaDonutState(account: state).percent, 0)
                XCTAssertEqual(state.quotaForDisplay.primaryRemainingPercent, 68)
                XCTAssertEqual(state.quotaForDisplay.lastUpdated, date)
                XCTAssertNil(try JSONDecoder().decode(AccountSnapshot.self, from: JSONEncoder().encode(state)).offlineReading)
                store.setNetworkAvailable(true)
                XCTAssertNil(store.state(for: "C1")?.offlineReading)
            }
            XCTAssertNil(AccountSnapshot.OfflineReading(old, now: date.addingTimeInterval(CachePolicy.lifetime)))
        }
    }

    func testOnlineRestoreFiltersExpiredFixedWindowsAndKeepsOfflineEvidence() async throws {
        for provider in [ProviderID.codex, .claude] {
            let f = Fixture(provider)
            defer { f.cleanup() }
            let stale = Date().addingTimeInterval(-900)
            let future = Date().addingTimeInterval(7200)
            let old = QuotaWindow(id: "model:old", kind: .model, remaining: 17, resetAt: stale, minutes: 10080)
            let live = QuotaWindow(id: "model:live", kind: .model, remaining: 30, resetAt: future, minutes: 10080)
            f.preferences.updateQuotaSnapshot(for: f.home, snapshot: .init(usedPercent: 91, resetAt: stale,
                secondaryUsedPercent: 32, secondaryResetAt: future, primaryWindowMinutes: 300, secondaryWindowMinutes: 10080,
                lastUpdated: stale.addingTimeInterval(-60), email: "first", additionalWindows: [old, live],
                detailWindows: [old, live], provider: provider))
            let online = try XCTUnwrap(f.store().state(for: "C1"))
            XCTAssertEqual(online.status, .loading)
            XCTAssertTrue(online.isWaitingForRefresh)
            if provider.capabilities.requiresQuotaOwner {
                for network in [AccountSnapshotStore.NetworkState.online, .pending, .offline] {
                    let state = try XCTUnwrap(f.store(network: network).state(for: "C1"))
                    XCTAssertNil(state.primaryUsedPercent)
                    XCTAssertNil(state.secondaryUsedPercent)
                    XCTAssertTrue(state.additionalWindows.isEmpty)
                    XCTAssertTrue(state.detailWindows.isEmpty)
                }
                continue
            }
            let fixed = provider.capabilities.resetClock == .fixed
            XCTAssertEqual(online.primaryResetAt, fixed ? nil : stale)
            XCTAssertEqual(online.primaryWindowMinutes, fixed ? nil : 300)
            XCTAssertEqual(online.primaryUsedPercent, fixed ? nil : 91)
            XCTAssertEqual(online.secondaryResetAt, future)
            XCTAssertEqual(online.secondaryUsedPercent, 32)
            XCTAssertEqual(online.additionalWindows, fixed ? [live] : [old, live])
            XCTAssertEqual(online.detailWindows, fixed ? [live] : [old, live])
            XCTAssertFalse(online.hasPingBalance)
            for network in [AccountSnapshotStore.NetworkState.pending, .offline] {
                let state = try XCTUnwrap(f.store(network: network).state(for: "C1"))
                XCTAssertEqual(state.primaryResetAt, stale)
                XCTAssertEqual(state.primaryUsedPercent, 91)
                XCTAssertEqual(state.additionalWindows, [old, live])
                XCTAssertFalse(state.hasPingBalance)
            }
        }
    }

    func testQueuedOnlineEventWithUnsatisfiedLivePathDoesNotLoseStartupOrRecovery() async {
        for initialOffline in [false, true] {
            let fixture = Fixture(.antigravity)
            defer { fixture.cleanup() }
            let store = fixture.store(network: .pending)
            let controller = QuotaMonitoringController(store: store, preferences: fixture.preferences)
            defer { controller.stop() }
            var starts = 0
            var events = [Bool]()
            var paths = [AccountSnapshotStore.NetworkState]()
            controller.onPathChange = { state in
                XCTAssertEqual(state, store.networkState)
                paths.append(state)
            }
            controller.onStartupFinished = { starts += 1 }
            controller.onNetworkChange = { events.append($0) }
            if initialOffline { controller.networkChanged(available: false) }
            store.pathIsSatisfied = { false }
            controller.networkChanged(available: true)
            XCTAssertEqual(store.networkState, .offline)
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(fixture.reads, 0)
            store.pathIsSatisfied = { true }
            controller.networkChanged(available: true)
            controller.networkChanged(available: true)
            XCTAssertEqual(paths, [.offline, .online])
            XCTAssertEqual(events, [false])
            await waitUntil { !controller.isStarting }
            XCTAssertEqual(paths, [.offline, .online])
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(events, [false, true])
            XCTAssertEqual(fixture.reads, 1)
            XCTAssertEqual(store.state(for: "C1")?.status, .normal)
            XCTAssertTrue(controller.refreshService.isRunning)
        }
    }

    func testOfflineDefersAuthenticationAndServiceRequestsUntilConnected() async {
        let fixture = Fixture(.claude)
        defer { fixture.cleanup() }
        let source = LegacySource()
        let store = AccountSnapshotStore(configs: fixture.configs, preferencesStore: fixture.preferences,
                                         claudeCacheService: source, networkState: .pending)
        let status = OpenAIServiceStatusStore(fetchSnapshot: {
            .init(checkedAt: Date(), serviceNames: ["fixture"], overallStatus: "operational")
        })
        status.canRefresh = { store.canRefresh }
        store.setNetworkAvailable(false)
        await store.waitForInitialCache()
        await status.refresh().value
        XCTAssertNil(status.snapshot)
        XCTAssertNil(store.state(for: "C1")?.lastUpdated)
        XCTAssertEqual(source.reads.withLock { $0 }, 0)
        store.setNetworkAvailable(true)
        await store.waitForInitialCache()
        await status.refresh().value
        XCTAssertNotNil(status.snapshot)
        XCTAssertEqual(source.reads.withLock { $0 }, 1)
        XCTAssertEqual(store.state(for: "C1")?.primaryUsedPercent, 33)
    }

    func testOfflineLocalFallbackKeepsItsOriginalUTCDate() async {
        let yesterday = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = OSAllocatedUnfairLock(initialState: yesterday)
        let tokens = AccountTokenUsageStore(now: { clock.withLock { $0 } })
        var account = AccountSnapshot(id: "C1", email: "first", status: .normal)
        tokens.loader = { _ in .failure(.timeout) }
        tokens.localTodayLoader = { _ in
            TokenUsageSnapshot(generatedAt: yesterday, dailyPoints: [], today: .init(inputTokens: 123))
        }
        await tokens.refresh(for: account)?.value
        tokens.suspendForNetworkLoss()
        account.status = .offline
        clock.withLock { $0 = yesterday.addingTimeInterval(86400) }
        let chart = AccountUsageCalendar(snapshot: nil, now: tokens.displayDate(for: account))
        XCTAssertEqual(tokens.folderTodaySnapshot(for: account)?.today.totalTokens, 123)
        XCTAssertNil(chart.day(at: yesterday).tokens)
        XCTAssertNil(chart.day(at: yesterday.addingTimeInterval(86400)).tokens)
        account.status = .normal
        XCTAssertNil(tokens.folderTodaySnapshot(for: account))
    }

    func testOfflineDropsScheduledReminderAndBoundary() async {
        let now = Date()
        var account = AccountSnapshot(id: "C1", email: "first", primaryUsedPercent: 37, secondaryUsedPercent: 21,
                                      primaryResetAt: now.addingTimeInterval(600), lastUpdated: now, status: .normal)
        account.primaryResetObservation = .stableObserved
        let scheduler = QuotaResetScheduler(refresh: { _ in XCTFail("Unexpected boundary read"); return nil },
                                            notify: { _ in XCTFail("Unexpected reminder") })
        scheduler.reconcile(states: [account], reminderMinutes: 5, now: now)
        account.status = .offline
        scheduler.reconcile(states: [account], reminderMinutes: 5, now: now)
        await scheduler.tick(now: now.addingTimeInterval(300))
        await scheduler.tick(now: now.addingTimeInterval(600))
    }

    func testLossKeepsAllProviderWindowsAndDisablesLiveActions() async throws {
        for provider in [ProviderID.codex, .claude, .antigravity] {
            let fixture = Fixture(provider)
            defer { fixture.cleanup() }
            let store = fixture.store()
            await store.refreshAll()
            let online = try XCTUnwrap(store.state(for: "C1"))
            let cache = fixture.preferences.quotaSnapshot(for: fixture.home)
            XCTAssertEqual(cache?.provider, provider)
            XCTAssertEqual(cache?.email, online.email)
            let controller = QuotaMonitoringController(store: store, preferences: fixture.preferences)
            controller.networkChanged(available: false)
            controller.setEnabled(true)
            controller.restart(minutes: 10)
            XCTAssertFalse(controller.refreshService.isRunning)
            await controller.checks.refreshAll()
            await store.refreshAll()
            let manual = await store.refresh(accountID: "C1", forceFresh: true)
            let preflight = await controller.checks.observe(accountID: "C1")
            XCTAssertFalse(manual)
            XCTAssertEqual(preflight, .superseded)
            XCTAssertEqual(fixture.reads, 1)
            let offline = try XCTUnwrap(store.state(for: "C1"))
            var expected = online
            expected.status = .offline
            XCTAssertEqual(offline, expected)
            XCTAssertEqual(fixture.preferences.quotaSnapshot(for: fixture.home), cache)
            XCTAssertEqual(store.state(for: "C2")?.status, .notConfigured)
            XCTAssertEqual(QuotaDonutPresentation(account: offline).centerPercent, 63)
            XCTAssertEqual(QuotaDonutPresentation(account: offline).ringPercent, 42)
            XCTAssertEqual(QuotaDonutState(account: offline), .value(42))
            XCTAssertEqual(NotchQuotaPresentation(account: offline).numberPercent, 63)
            XCTAssertEqual(NotchQuotaPresentation(account: offline).overall, 42)
            XCTAssertEqual(AccountQuotaSection.standardCards(for: offline).map(\.remaining), [63, 79])
            XCTAssertEqual(AccountDetailView.statusText(for: offline), "오프라인")
            XCTAssertNil(AccountDashboardFormatting.fiveHourResetNotice(for: offline))
            XCTAssertFalse(AccountDashboardActionState.canRunProbe(account: offline, isRunning: false))
            XCTAssertNotNil(AccountDashboardDefaults.probePreflightFailure(
                expected: online, current: offline, outcome: .succeeded(applied: true), cancelled: false))
            let credit = RateLimitResetCredits.Credit(id: "credit")
            XCTAssertFalse(ResetCreditRedemptionStore().canUse(credit, for: offline))
            controller.stop()
        }
    }

    func testColdOfflineStartupRestoresExpiredSQLiteQuotaAndTokensWithoutResettingThem() async throws {
        for provider in [ProviderID.codex, .claude] {
            let fixture = Fixture(provider)
            defer { fixture.cleanup() }
            let database = fixture.root.appendingPathComponent("quota.sqlite")
            let tokenDatabase = fixture.root.appendingPathComponent("usage.sqlite")
            let updated = Date().addingTimeInterval(-60)
            let expired = updated.addingTimeInterval(30)
            try SQLiteQuotaSnapshotStore(databaseURL: database).save([fixture.home.path: .init(
                usedPercent: 73, resetAt: expired, lastUpdated: updated, email: "first", provider: provider)])
            let usage = try fixture.usage(total: 120)
            try SQLiteAccountTokenUsageStore(databaseURL: tokenDatabase).save(usage, home: fixture.home.path)
            let preferences = fixture.makePreferences(database: database)
            let store = AccountSnapshotStore(configs: fixture.configs, preferencesStore: preferences, networkState: .pending)
            let controller = QuotaMonitoringController(store: store, preferences: preferences)
            var finishes = 0
            controller.onStartupFinished = { finishes += 1 }
            controller.networkChanged(available: false)
            controller.networkChanged(available: false)
            XCTAssertEqual(finishes, 1)
            XCTAssertFalse(controller.isStarting)
            await store.waitForInitialCache()
            let offline = try XCTUnwrap(store.state(for: "C1"))
            XCTAssertEqual(offline.status, .offline)
            if provider.capabilities.requiresQuotaOwner {
                XCTAssertNil(offline.primaryRemainingPercent)
                XCTAssertNil(offline.primaryResetAt)
                XCTAssertNil(offline.lastUpdated)
                XCTAssertNil(offline.email)
                continue
            }
            XCTAssertEqual(offline.primaryRemainingPercent, 27)
            XCTAssertEqual(offline.primaryResetAt, expired)
            XCTAssertEqual(offline.lastUpdated, updated)
            XCTAssertEqual(QuotaDonutState(account: offline), .fiveHourOnly(27))
            let tokens = AccountTokenUsageStore(databaseURL: tokenDatabase)
            tokens.restore(accounts: store.states, homes: ["C1": fixture.home])
            await tokens.waitForPersistence()
            if provider.capabilities.tokenSource == .claudeLocal {
                XCTAssertNil(tokens.snapshot(for: offline), "재인증 전에 조직별 사용량 복원 금지")
            } else {
                XCTAssertEqual(tokens.snapshot(for: offline), usage)
            }
            XCTAssertNil(tokens.refresh(for: offline, force: true))
            XCTAssertFalse(tokens.hasFailed(for: offline))
        }
    }

    func testOfflineReconfigurationNeverBorrowsAnotherConnectionOrGlobalLogin() async throws {
        let fixture = Fixture(.codex)
        defer { fixture.cleanup() }
        let store = fixture.store()
        await store.refreshAll()
        store.setNetworkAvailable(false)
        var configs = fixture.configs
        let other = fixture.root.appendingPathComponent("other")
        configs[0] = AccountConfig(id: "C1", home: other, position: .left, provider: .claude, connectionID: UUID())
        store.reconfigure(configs)
        let empty = try XCTUnwrap(store.state(for: "C1"))
        XCTAssertEqual(empty.status, .offline)
        XCTAssertNil(empty.email)
        XCTAssertNil(NotchQuotaPresentation(account: empty).numberPercent)
        XCTAssertFalse(QuotaDonutState(account: empty).isLoading)
        XCTAssertFalse(QuotaDonutState(account: empty).showsErrorRing)
        fixture.preferences.updateQuotaSnapshot(for: other, snapshot: .init(
            usedPercent: 45, lastUpdated: Date(), email: "unverified", provider: .antigravity))
        configs[0] = AccountConfig(id: "C1", home: other, position: .left, provider: .antigravity, connectionID: UUID())
        store.reconfigure(configs)
        XCTAssertNil(store.state(for: "C1")?.primaryRemainingPercent)
        XCTAssertNil(store.state(for: "C1")?.email)
        configs[0] = .unconfigured(id: "C1", position: .left)
        store.reconfigure(configs)
        XCTAssertEqual(store.state(for: "C1")?.status, .notConfigured)
    }

    func testReconnectSupersedesBlockedStartupAndIgnoresLateLogoutWithPollingOff() async throws {
        let fixture = Fixture(.antigravity)
        defer { fixture.cleanup() }
        fixture.preferences.updateAutomaticRefresh(false)
        let gate = Gate()
        fixture.block = gate
        let store = fixture.store(network: .pending)
        let controller = QuotaMonitoringController(store: store, preferences: fixture.preferences)
        defer { controller.stop() }
        await controller.checks.refreshAll()
        XCTAssertEqual(fixture.reads, 0)
        controller.networkChanged(available: true)
        await waitUntil { gate.waiting }
        controller.networkChanged(available: false)
        XCTAssertEqual(store.state(for: "C1")?.status, .offline)
        fixture.block = nil
        controller.networkChanged(available: true)
        controller.networkChanged(available: true)
        await waitUntil { !controller.isStarting }
        XCTAssertEqual(store.state(for: "C1")?.status, .normal)
        XCTAssertEqual(fixture.reads, 2)
        XCTAssertFalse(controller.refreshService.isRunning)
        gate.release()
        await store.shutdown()
        XCTAssertEqual(store.state(for: "C1")?.email, "first")
        XCTAssertEqual(store.state(for: "C1")?.status, .normal)
    }

    func testPathLossBeforeCallbackRejectsLateResponseButOnlineLogoutStillClearsCache() async throws {
        let fixture = Fixture(.codex)
        defer { fixture.cleanup() }
        let store = fixture.store()
        await store.refreshAll()
        let gate = Gate()
        fixture.block = gate
        let pending = Task { await store.refreshOutcome(accountID: "C1") }
        await waitUntil { gate.waiting }
        store.pathIsSatisfied = { false }
        gate.release()
        let outcome = await pending.value
        XCTAssertEqual(outcome, .superseded)
        store.setNetworkAvailable(false)
        XCTAssertEqual(store.state(for: "C1")?.primaryRemainingPercent, 63)
        XCTAssertNotNil(fixture.preferences.quotaSnapshot(for: fixture.home))
        fixture.block = nil
        fixture.response = .loginRequired
        store.pathIsSatisfied = { true }
        store.setNetworkAvailable(true)
        await store.refresh(accountID: "C1")
        store.setNetworkAvailable(false)
        XCTAssertEqual(store.state(for: "C1")?.status, .loginRequired)
        XCTAssertNil(store.state(for: "C1")?.primaryRemainingPercent)
        XCTAssertNil(fixture.preferences.quotaSnapshot(for: fixture.home))
    }

    func testOfflineVerificationCannotResumeAcrossRapidReconnect() async throws {
        let fixture = Fixture(.codex)
        defer { fixture.cleanup() }
        let store = fixture.store()
        var resets = 0
        store.onEarlyQuotaReset = { _ in resets += 1 }
        let gate = Gate()
        let checks = QuotaRefreshCoordinator(store: store, sleep: { _ in await gate.wait() })
        let initial = Task { await checks.refresh(accountID: "C1", startup: true) }
        await waitUntil { gate.waiting }
        XCTAssertTrue(store.state(for: "C1")?.isResetVerificationPending == true)
        store.setNetworkAvailable(false)
        XCTAssertFalse(store.state(for: "C1")?.isResetVerificationPending == true)
        fixture.used = 0
        store.setNetworkAvailable(true)
        await checks.refresh(accountID: "C1")
        gate.release()
        await initial.value
        XCTAssertEqual(fixture.reads, 2)
        XCTAssertEqual(resets, 0)
        XCTAssertEqual(store.state(for: "C1")?.primaryUsedPercent, 0)
        XCTAssertEqual(store.state(for: "C1")?.resetChanges, [])
    }

    func testTokenRecoveryWaitsForVerifiedIdentityAndBypassesFiveMinuteLimit() async throws {
        for provider in [ProviderID.codex, .claude, .antigravity] {
            let fixture = Fixture(provider)
            defer { fixture.cleanup() }
            let store = fixture.store()
            await store.refreshAll()
            let account = try XCTUnwrap(store.state(for: "C1"))
            let tokens = AccountTokenUsageStore()
            let old = try fixture.usage(total: 123)
            let new = try fixture.usage(total: 234)
            var reads = 0
            tokens.loader = { _ in reads += 1; return .success(reads == 1 ? old : new) }
            tokens.restore(accounts: [account], homes: [:])
            await tokens.refresh(for: account)?.value
            XCTAssertNil(tokens.refresh(for: account))
            store.setNetworkAvailable(false)
            let offline = try XCTUnwrap(store.state(for: "C1"))
            tokens.restore(accounts: [offline], homes: [:])
            tokens.suspendForNetworkLoss()
            XCTAssertEqual(tokens.snapshot(for: offline), old)
            var loading = offline
            loading.status = .loading
            tokens.restore(accounts: [loading], homes: [:])
            XCTAssertNil(tokens.refresh(for: loading, force: true))
            XCTAssertEqual(reads, 1)
            tokens.restore(accounts: [account], homes: [:])
            tokens.restore(accounts: [account], homes: [:])
            await waitUntil { !tokens.isLoading(for: account) }
            XCTAssertEqual(tokens.snapshot(for: account), new)
            XCTAssertEqual(reads, 2)
            tokens.restore(accounts: [offline], homes: [:])
            tokens.suspendForNetworkLoss()
            var changed = account
            changed.email = "second"
            tokens.restore(accounts: [changed], homes: [:])
            XCTAssertNil(tokens.snapshot(for: changed))
            XCTAssertFalse(tokens.isLoading(for: changed))
        }
    }

    func testCancelledGlobalLoginReadCannotEraseOfflineUsage() async throws {
        let fixture = Fixture(.antigravity)
        defer { fixture.cleanup() }
        let tokens = AccountTokenUsageStore()
        let account = AccountSnapshot(id: "C1", email: "first", status: .normal, provider: .antigravity)
        let usage = try fixture.usage(total: 345)
        tokens.loader = { _ in .success(usage) }
        await tokens.refresh(for: account)?.value
        let gate = Gate()
        tokens.loader = { _ in await gate.wait(); return .failure(.cancelled) }
        let read = try XCTUnwrap(tokens.refresh(for: account, force: true))
        await waitUntil { gate.waiting }
        var offline = account
        offline.status = .offline
        tokens.restore(accounts: [offline], homes: [:])
        tokens.suspendForNetworkLoss()
        gate.release()
        await read.value
        XCTAssertEqual(tokens.snapshot(for: offline), usage)
        XCTAssertFalse(tokens.hasFailed(for: offline))
        XCTAssertFalse(tokens.isLoading(for: offline))
    }

    func testFirstDashboardVisitWhileOfflineIsRetriedAfterRecovery() async throws {
        let fixture = Fixture(.claude)
        defer { fixture.cleanup() }
        let tokens = AccountTokenUsageStore()
        var account = AccountSnapshot(id: "C1", email: "first", status: .offline, provider: .claude)
        let usage = try fixture.usage(total: 77)
        tokens.loader = { _ in .success(usage) }
        tokens.restore(accounts: [account], homes: [:])
        XCTAssertNil(tokens.refresh(for: account))
        account.status = .normal
        account.verifiedLoginID = "fixture-owner"
        tokens.restore(accounts: [account], homes: [:])
        await waitUntil { !tokens.isLoading(for: account) }
        XCTAssertEqual(tokens.snapshot(for: account), usage)
    }

    private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !ready(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(ready(), file: file, line: line)
    }
}

private struct LegacySource: LegacySnapshotSource {
    let reads = OSAllocatedUnfairLock(initialState: 0)
    func hasSnapshot(home: URL) -> Bool { true }
    func readSnapshot(for config: AccountConfig) -> AccountSnapshot {
        reads.withLock { $0 += 1 }
        var state = AccountSnapshot(id: config.id, email: "first", primaryUsedPercent: 33, lastUpdated: Date(),
                                    status: .normal, provider: config.provider)
        state.quotaOwnerID = "org-a"
        return state
    }
}

@MainActor
private final class Gate {
    var waiting: Bool { continuation != nil }
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor
private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "OfflineTests-" + UUID().uuidString
    let provider: ProviderID
    var home: URL { root.appendingPathComponent("account") }
    lazy var preferences = makePreferences()
    lazy var configs: [AccountConfig] = [
        .init(id: "C1", home: home, position: .left, provider: provider, connectionID: UUID()),
        .unconfigured(id: "C2", position: .left), .unconfigured(id: "C3", position: .right),
        .unconfigured(id: "C4", position: .right)
    ]
    var reads = 0
    var block: Gate?
    var response: AccountStatus = .normal
    var used = 37.0
    private let reset = Date().addingTimeInterval(3600)

    init(_ provider: ProviderID) { self.provider = provider }
    func makePreferences(database: URL? = nil) -> PreferencesStore {
        PreferencesStore(userDefaults: UserDefaults(suiteName: suite)!,
                         defaultPaths: [home.path, "", "", ""], quotaDatabaseURL: database)
    }
    func cleanup() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    func usage(total: Double) throws -> AccountTokenUsage {
        var usage = try AccountTokenUsage(result: .object(["summary": .object(["lifetimeTokens": .number(total)])]),
                                          accountEmail: "first", source: XCTUnwrap(provider.capabilities.tokenSource))
        if provider.capabilities.tokenSource == .claudeLocal { usage.localOwner = "fixture-owner" }
        return usage
    }
    func store(network: AccountSnapshotStore.NetworkState = .online) -> AccountSnapshotStore {
        AccountSnapshotStore(configs: configs, preferencesStore: preferences, networkState: network) { _ in
            await self.read()
        }
    }
    private func read() async -> AccountSnapshot {
        reads += 1
        if let block {
            await block.wait()
            return .init(id: "C1", status: .loginRequired)
        }
        guard response == .normal else { return .init(id: "C1", status: response) }
        var result = AccountSnapshot(id: "C1", email: "first", planType: "pro",
            primaryUsedPercent: used, secondaryUsedPercent: 21, primaryResetAt: reset,
            secondaryResetAt: reset, resetCredits: .init(availableCount: 1, credits: [.init(id: "credit")]),
            lastUpdated: Date(), status: .normal, provider: provider)
        if provider.capabilities.tokenSource == .claudeLocal { result.verifiedLoginID = "fixture-owner" }
        result.additionalWindows = [.init(id: "model:test", kind: .model, remaining: 42, resetAt: reset, minutes: 10080)]
        return result
    }
}
