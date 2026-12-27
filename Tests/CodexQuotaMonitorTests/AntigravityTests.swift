import XCTest
import Combine
import Foundation
import QuotaCore
@testable import QuotaFeatures
import QuotaInfrastructure
@testable import ProviderAntigravity
@testable import QuotaUI

private final class FixtureCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = [[String]]()
    private let changed: Bool
    private let failUsage: Bool
    init(changed: Bool, failUsage: Bool = false) {
        self.changed = changed
        self.failUsage = failUsage
    }
    func run(_ args: [String]) throws -> Data {
        try lock.withLock {
            calls.append(args)
            switch args {
            case ["login", "--status"]:
                let name = changed && calls.count > 1 ? "second" : "first"
                return Data("Signed in as \(name)@example.org (Google OAuth).\n".utf8)
            case ["usage", "--json"]:
                if failUsage { throw AntigravityCLI.Failure.timeout }
                return report([bucket("gemini-5h", 0.45)])
            default: throw AntigravityCLI.Failure.command
            }
        }
    }
    var commands: [[String]] { lock.withLock { calls } }
}

private func bucket(_ id: String, _ fraction: Any, reset: String? = nil) -> [String: Any] {
    var value: [String: Any] = ["id": id, "window": id.hasSuffix("5h") ? "5h" : "weekly",
                                "remaining_fraction": fraction]
    value["reset_time"] = reset
    return value
}
private func report(_ buckets: [[String: Any]]) -> Data {
    let value: [String: Any] = ["status": "SUCCESS", "command": ["name": "usage",
        "data": ["groups": [["buckets": buckets], ["buckets": []]]]]]
    return try! JSONSerialization.data(withJSONObject: value)
}

@MainActor
final class AntigravityTests: XCTestCase {
    private var config: AccountConfig {
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli")
        return AccountConfig(id: "C1", home: home, position: .left, provider: .antigravity)
    }

    private func parse(_ buckets: [[String: Any]]) throws -> AccountSnapshot {
        try UsageReport.snapshot(report(buckets), accountID: "C1", email: "first@example.org", now: Date())
    }

    func testWindowsUseStableIDsAndSharedPoolNeverAffectsNotch() async throws {
        let state = try parse([bucket("3p-weekly", 0), bucket("gemini-weekly", 1, reset: "2099-02-02T10:00:00+09:00"),
                               bucket("3p-5h", 0.03), bucket("gemini-5h", 0.73, reset: "2099-02-02T01:00:00.000Z")])
        XCTAssertEqual(state.notchRemaining.short, 73)
        XCTAssertEqual(state.notchRemaining.weekly, 100)
        XCTAssertEqual(state.detailWindows.map(\.remaining), [3, 0])
        XCTAssertEqual(state.primaryResetAt, try XCTUnwrap(state.secondaryResetAt))
        XCTAssertEqual(state.observations.count, 2)
        XCTAssertEqual(state.provider.capabilities.resetClock, .fixed)
        XCTAssertTrue(state.provider.capabilities.windowAnchorPing)
        XCTAssertEqual(state.provider.capabilities.pingPolicy, .automaticModel)
        XCTAssertEqual(state.provider.capabilities.tokenUsage, .localFolder)
        XCTAssertEqual(state.provider.capabilities.sessionActivity, .recentActivity)
        XCTAssertEqual(state.provider.capabilities.serviceName, "Gemini")
        XCTAssertEqual(state.provider.capabilities.serviceStatusURL?.host, "aistudio.google.com")
        XCTAssertEqual(try JSONDecoder().decode(AccountSnapshot.self, from: JSONEncoder().encode(state)), state)
    }

    func testWeeklyOnlyDoesNotInventSessionMetadataOrPlan() async throws {
        let weekly = try parse([bucket("gemini-weekly", 0.72, reset: "2099-03-03T03:00:00Z"), bucket("3p-5h", 0.6)])
        XCTAssertNil(weekly.primaryRemainingPercent)
        XCTAssertNil(weekly.primaryWindowMinutes)
        XCTAssertNil(weekly.primaryResetAt)
        XCTAssertNil(weekly.planType)
        XCTAssertEqual(weekly.secondaryWindowMinutes, 10080)
        XCTAssertNotNil(weekly.secondaryResetAt)
        XCTAssertTrue(weekly.hasOnlyWeeklyPingWindow)
        XCTAssertTrue(weekly.hasPingBalance)
        XCTAssertTrue(UsageWindowProbeSection(account: weekly).canRun)
        let short = try parse([bucket("gemini-5h", 0.5)])
        XCTAssertEqual(short.primaryWindowMinutes, 300)
        XCTAssertNil(short.secondaryWindowMinutes)
        XCTAssertFalse(short.hasPingBalance)
    }

    func testPartialDataKeepsZeroAndStableSlots() async throws {
        for invalid: Any in [true, "0", NSNull(), -0.01, 1.01] as [Any] {
            let state = try parse([bucket("gemini-5h", invalid), bucket("gemini-weekly", 0)])
            XCTAssertNil(state.notchRemaining.short)
            XCTAssertEqual(state.notchRemaining.weekly, 0)
            XCTAssertEqual(AccountQuotaSection.standardCards(for: state).map(\.remaining), [nil, 0])
        }
        let state = try parse([bucket("3p-weekly", 1)])
        XCTAssertNil(state.notchRemaining.weekly)
        XCTAssertNil(state.notchRemaining.short)
        XCTAssertEqual(state.detailWindows.count, 1)
        XCTAssertThrowsError(try parse([bucket("other-weekly", 1)]))
    }

    func testAmbiguousOrMismatchedBucketsAreIsolated() async throws {
        var wrong = bucket("gemini-5h", 0.95)
        wrong["window"] = "weekly"
        let weekly = bucket("gemini-weekly", 0.22, reset: "bad")
        let short = bucket("gemini-5h", 1)
        let validWeek = bucket("gemini-weekly", 0.72)
        let unnamed: [String: Any] = ["window": "5h", "remaining_fraction": 1]
        for input in [[short, weekly], [short, validWeek, validWeek], [short, bucket("gemini-weekly", false)],
                      [unnamed, validWeek], [bucket(" ", 1), validWeek], [bucket(" gemini-5h ", 1), validWeek]] {
            let state = try parse(input)
            XCTAssertTrue(state.ambiguousPingQuota)
            XCTAssertFalse(state.hasOnlyWeeklyPingWindow)
            XCTAssertFalse(state.hasPingBalance)
        }
        XCTAssertTrue(try parse([short, validWeek]).hasPingBalance)
        for input in [[wrong, weekly], [bucket("gemini-5h", 0), bucket("gemini-5h", 1), weekly]] {
            let state = try parse(input)
            XCTAssertNil(state.primaryRemainingPercent)
            XCTAssertNil(state.secondaryResetAt)
            XCTAssertEqual(state.secondaryRemainingPercent, 22)
            XCTAssertFalse(state.hasOnlyWeeklyPingWindow)
            XCTAssertFalse(UsageWindowProbeSection(account: state).canRun)
        }
    }

    func testReadOnlyCommandsAndLoginChange() async {
        for changed in [false, true] {
            let cli = FixtureCLI(changed: changed)
            let state = await AntigravityAdapter(config: config, run: cli.run).fetchQuota()
            XCTAssertEqual(cli.commands, [["login", "--status"], ["usage", "--json"], ["login", "--status"]])
            XCTAssertEqual(state.status, changed ? .loginRequired : .normal)
            XCTAssertEqual(state.primaryRemainingPercent, changed ? nil : 45)
            XCTAssertEqual(state.email, changed ? nil : "first@example.org")
        }
    }

    func testScopeAndCLIErrorMapping() async {
        XCTAssertFalse(ProviderRegistry.detect(config.home.deletingLastPathComponent()).contains(.antigravity))
        XCTAssertFalse(ProviderRegistry.suggestions(home: FileManager.default.homeDirectoryForCurrentUser,
                                                   environment: [:], excluding: []).contains(config.home.path))
        for (error, status) in [(AntigravityCLI.Failure.missing,AccountStatus.codexNotFound), (.login,.loginRequired),
                                (.timeout,.timeout), (.invalid,.error)] {
            let state = await AntigravityAdapter(config: config, run: { _ in throw error }).fetchQuota()
            XCTAssertEqual(state.status, status)
            XCTAssertNil(state.email)
        }
    }

    func testFixedSchedulesAreReadyImmediatelyAndCacheVerifiedQuota() async throws {
        let suite = "CurrentLogin." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = PreferencesStore(userDefaults: defaults)
        let sample = try parse([bucket("gemini-5h", 0.4, reset: "2099-01-01T09:00:00Z"), bucket("gemini-weekly", 1)])
        let store = AccountSnapshotStore(configs: [config], preferencesStore: prefs, stateLoader: { _ in sample })
        let checks = QuotaRefreshCoordinator(store: store, sleep: { _ in XCTFail("Unexpected duplicate usage query") })
        await checks.refresh(accountID: "C1", startup: true)
        let state = try XCTUnwrap(store.state(for: "C1"))
        XCTAssertEqual(state.primaryResetObservation, .stableObserved)
        XCTAssertNil(state.secondaryResetEvidence)
        let cached = try XCTUnwrap(prefs.quotaSnapshot(for: config.home))
        XCTAssertEqual(cached.email, sample.email)
        XCTAssertEqual(cached.primaryRemainingPercent, 40)
        XCTAssertEqual(cached.primaryResetEvidence, state.primaryResetEvidence)
    }

    func testMissingCurrentLoginPathWaitsForConfirmationAcrossRestarts() async throws {
        let suite = "AgyMissing." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let file = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        let absent = AccountPathFileSystem { _ in .init(exists: false, isDirectory: false, isReadable: false) }
        let path = config.home.path
        for paths: [String]? in [[path, "", "", ""], nil] {
            let prefs = PreferencesStore(userDefaults: defaults, defaultPaths: paths,
                                         fileSystem: absent, configurationFile: file)
            XCTAssertNil(prefs.connectionIDs["C1"])
            XCTAssertEqual(prefs.slots.first?.pendingPath, path)
            XCTAssertTrue(prefs.monitoredAccounts.isEmpty)
            XCTAssertFalse(prefs.accountConfigs[0].isConfigured)
            XCTAssertEqual(try file.read()?.slots?.first?.pendingPath, path)
        }
    }

    func testSQLiteRestartWaitsForLoginAndRetainsOnlyVerifiedQuotaOnTimeout() async throws {
        let suite = "AgyCache." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let file = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        let url = root.appendingPathComponent("app.sqlite")
        let database = SQLiteQuotaSnapshotStore(database: AppDatabase(url: url))
        // A restart has a confirmed connection even on a runner without a local agy installation.
        let connection = Connection(folderPath: config.home.path, provider: .antigravity)
        let slots = [Slot(index: 1, connection: connection), Slot(index: 2), Slot(index: 3), Slot(index: 4)]
        let settings = AppPreferencesPayload(accountPaths: slots.map(\.path), enabledAccountIDs: ["C1"],
            accountDisplayOrder: AccountConfig.stableAccountIDs, refreshIntervalMinutes: 5,
            resetReminderMinutes: 5, activityNotificationDurationSeconds: 3,
            showAccountLabels: false, launchAtLogin: false)
        try file.saveV3(settings: settings, history: InstallationHistory(hasRegisteredAccount: true),
                        removed: false, slots: slots)
        let absent = AccountPathFileSystem { _ in .init(exists: false, isDirectory: false, isReadable: false) }
        let prefs = PreferencesStore(userDefaults: defaults, fileSystem: absent, configurationFile: file, quotaStore: database)
        let id = try XCTUnwrap(prefs.connectionIDs["C1"])
        XCTAssertEqual(id, connection.id.uuidString)
        let sample = try parse([bucket("gemini-5h", 0.9899333119392395, reset: "2099-01-01T01:00:00Z"),
                                bucket("gemini-weekly", 0.86, reset: "2099-01-02T01:00:00Z"),
                                bucket("3p-5h", 0.12, reset: "2099-01-01T01:00:00Z")])
        let first = AccountSnapshotStore(configs: prefs.accountConfigs, preferencesStore: prefs) { _ in sample }
        await first.refresh(accountID: "C1")
        await prefs.waitForCacheIO()
        XCTAssertNil(prefs.cacheError)
        let rows = try database.load()
        XCTAssertEqual(Array(rows.keys), [id])
        XCTAssertEqual(rows[id]?.provider, .antigravity)
        XCTAssertEqual(rows[id]?.detailWindows, sample.detailWindows)
        XCTAssertEqual(rows[id]?.primaryRemainingPercent, sample.primaryRemainingPercent)
        XCTAssertNotNil(rows[id]?.primaryResetEvidence)

        let reopened = PreferencesStore(userDefaults: defaults, fileSystem: absent, configurationFile: file,
            quotaStore: SQLiteQuotaSnapshotStore(database: AppDatabase(url: url)))
        XCTAssertEqual(reopened.connectionIDs["C1"], id)
        let cli = FixtureCLI(changed: false, failUsage: true)
        let store = AccountSnapshotStore(configs: reopened.accountConfigs, preferencesStore: reopened,
                                        networkState: .pending, loginAwareLoader: { config, onLogin in
            await AntigravityAdapter(config: config, run: cli.run).fetchQuota(onLogin: onLogin)
        })
        store.setNetworkAvailable(false)
        await store.waitForInitialCache()
        XCTAssertNil(store.state(for: "C1")?.email)
        XCTAssertNil(store.state(for: "C1")?.primaryRemainingPercent)
        XCTAssertTrue(cli.commands.isEmpty)
        var seen = [AccountSnapshot]()
        let sub = store.$states.sink { seen.append($0[0]) }
        defer { sub.cancel() }
        store.setNetworkAvailable(true)
        await store.refresh(accountID: "C1")
        XCTAssertEqual(cli.commands, [["login", "--status"], ["usage", "--json"], ["login", "--status"]])
        XCTAssertTrue(seen.contains { $0.isRefreshing && $0.primaryRemainingPercent == sample.primaryRemainingPercent })
        let failed = try XCTUnwrap(store.state(for: "C1"))
        XCTAssertEqual(failed.status, .timeout)
        XCTAssertEqual(failed.primaryRemainingPercent, sample.primaryRemainingPercent)
        XCTAssertEqual(failed.secondaryRemainingPercent, 86)
        XCTAssertEqual(failed.detailWindows, sample.detailWindows)
        XCTAssertEqual(failed.lastUpdated, sample.lastUpdated)
        XCTAssertTrue(seen.allSatisfy { $0.resetChanges.isEmpty && $0.status != .normal })
        await reopened.waitForCacheIO()
        XCTAssertEqual(try database.load(), rows)
    }

    func testChangedLoginOrLogoutNeverReusesPreviousQuotaAfterFailure() async throws {
        for changedDuringRead in [false, true] {
            let suite = "AgyChange." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let prefs = PreferencesStore(userDefaults: defaults)
            let owner = changedDuringRead ? "first@example.org" : "old@example.org"
            prefs.updateQuotaSnapshot(for: config.home, snapshot: .init(remainingPercent: 79,
                resetAt: Date().addingTimeInterval(3600), lastUpdated: Date(), email: owner, provider: .antigravity))
            let cli = FixtureCLI(changed: changedDuringRead, failUsage: true)
            let store = AccountSnapshotStore(configs: [config], preferencesStore: prefs, loginAwareLoader: { config, onLogin in
                await AntigravityAdapter(config: config, run: cli.run).fetchQuota(onLogin: onLogin)
            })
            var seen = [AccountSnapshot]()
            let sub = store.$states.sink { seen.append($0[0]) }
            defer { sub.cancel() }
            await store.refresh(accountID: "C1")
            let result = try XCTUnwrap(store.state(for: "C1"))
            XCTAssertEqual(result.status, changedDuringRead ? .loginRequired : .timeout)
            XCTAssertNil(result.primaryRemainingPercent)
            XCTAssertNil(prefs.quotaSnapshot(for: config.home))
            if !changedDuringRead { XCTAssertTrue(seen.allSatisfy { $0.email != owner }) }
        }
    }

    func testCancelledLoginCannotDropCacheAfterGoingOffline() async throws {
        let suite = "AgyCancelled." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = PreferencesStore(userDefaults: defaults)
        let cached = StoredQuota(remainingPercent: 72, resetAt: Date().addingTimeInterval(3600),
                                 lastUpdated: Date(), email: "first@example.org", provider: .antigravity)
        prefs.updateQuotaSnapshot(for: config.home, snapshot: cached)
        let (started, notify) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let store = AccountSnapshotStore(configs: [config], preferencesStore: prefs, loginAwareLoader: { config, onLogin in
            notify.yield(())
            for await _ in resume { break }
            await onLogin("different@example.org")
            return AccountSnapshot(id: config.id, status: .loginRequired, provider: config.provider)
        })
        let refresh = Task { await store.refresh(accountID: "C1") }
        var events = started.makeAsyncIterator()
        _ = await events.next()
        store.setNetworkAvailable(false)
        release.finish()
        _ = await refresh.value
        XCTAssertEqual(store.state(for: "C1")?.status, .offline)
        XCTAssertNil(store.state(for: "C1")?.email)
        XCTAssertEqual(prefs.quotaSnapshot(for: config.home), cached)
    }

    func testExpiredCacheNeverSynthesizesFullQuotaOrOverridesFreshReading() async throws {
        let suite = "AgyExpiry." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = PreferencesStore(userDefaults: defaults)
        prefs.updateQuotaSnapshot(for: config.home, snapshot: .init(remainingPercent: 75,
            resetAt: Date().addingTimeInterval(-1), secondaryRemainingPercent: 43,
            secondaryResetAt: Date().addingTimeInterval(3600), lastUpdated: Date().addingTimeInterval(-60),
            email: "first@example.org", provider: .antigravity))
        let cli = FixtureCLI(changed: false)
        let store = AccountSnapshotStore(configs: [config], preferencesStore: prefs, loginAwareLoader: { config, onLogin in
            await AntigravityAdapter(config: config, run: cli.run).fetchQuota(onLogin: onLogin)
        })
        var seen = [AccountSnapshot]()
        let sub = store.$states.sink { seen.append($0[0]) }
        defer { sub.cancel() }
        await store.refreshAll()
        let loading = try XCTUnwrap(seen.first { $0.isRefreshing && $0.email != nil })
        XCTAssertNil(loading.primaryRemainingPercent)
        XCTAssertNil(loading.primaryResetAt)
        XCTAssertEqual(loading.secondaryRemainingPercent, 43)
        XCTAssertEqual(store.state(for: "C1")?.primaryRemainingPercent, 45)
        XCTAssertNil(store.state(for: "C1")?.secondaryRemainingPercent)
        XCTAssertEqual(prefs.quotaSnapshot(for: config.home)?.primaryRemainingPercent, 45)
    }
}
