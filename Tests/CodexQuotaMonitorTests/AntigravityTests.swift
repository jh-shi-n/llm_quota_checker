import XCTest
import Foundation
import QuotaCore
import QuotaFeatures
import QuotaInfrastructure
@testable import ProviderAntigravity
@testable import QuotaUI

private final class FixtureCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = [[String]]()
    private let changed: Bool
    init(changed: Bool) { self.changed = changed }
    func run(_ args: [String]) throws -> Data {
        try lock.withLock {
            calls.append(args)
            switch args {
            case ["login", "--status"]:
                let name = changed && calls.count > 1 ? "second" : "first"
                return Data("Signed in as \(name)@example.org (Google OAuth).\n".utf8)
            case ["usage", "--json"]: return report([bucket("gemini-5h", 0.45)])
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
        for input in [[wrong, weekly], [bucket("gemini-5h", 0), bucket("gemini-5h", 1), weekly]] {
            let state = try parse(input)
            XCTAssertNil(state.primaryRemainingPercent)
            XCTAssertNil(state.secondaryResetAt)
            XCTAssertEqual(state.secondaryRemainingPercent, 22)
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

    func testFixedSchedulesAreReadyImmediatelyWithoutWritingGlobalLoginToCache() async throws {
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
        XCTAssertNil(prefs.quotaSnapshot(for: config.home))
    }
}
