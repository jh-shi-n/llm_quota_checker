import Foundation
import XCTest
import ProviderCodex
@testable import CodexQuotaMonitorKit

@MainActor
final class ConnectionFoundationTests: XCTestCase {
    private func fixture(_ body: @MainActor (URL, UserDefaults, AppConfigurationFile) async throws -> Void) async throws {
        let suite = "ConnectionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try await body(root, defaults, AppConfigurationFile(fileURL: root.appendingPathComponent("config.json")))
    }

    func testMigrationPinsProviderAndPreservesOrderWithoutRewritingBackup() async throws {
        try await fixture { root, defaults, file in
            let home = root.appendingPathComponent("work")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data().write(to: home.appendingPathComponent(".credentials.json"))
            let legacy = AppPreferencesPayload(accountPaths: ["", home.path, "", ""], enabledAccountIDs: ["C2"],
                accountDisplayOrder: ["C3", "C2", "C4", "C1"], refreshIntervalMinutes: 7, resetReminderMinutes: 5,
                activityNotificationDurationSeconds: 3, showAccountLabels: true, launchAtLogin: false,
                accountDisplayNames: ["C2": "업무"])
            let old = try JSONEncoder().encode(AppConfigurationDocument(schemaVersion: 2, settings: legacy))
            try old.write(to: file.fileURL)
            let first = PreferencesStore(userDefaults: defaults, configurationFile: file)
            let connection = try XCTUnwrap(first.slots[1].connection)
            XCTAssertEqual(connection.provider, .claude)
            XCTAssertEqual(connection.displayName, "업무")
            XCTAssertTrue(connection.isVisible)
            XCTAssertEqual(first.accountDisplayOrder, legacy.accountDisplayOrder)
            XCTAssertEqual(try file.read()?.schemaVersion, 3)
            try Data().write(to: home.appendingPathComponent("auth.json"))
            first.updatePingModel("gpt-6-luna")
            let next = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(next.slots[1].connection, connection)
            XCTAssertEqual(next.accountConfigs[1].provider, .claude)
            XCTAssertEqual(next.pingModel, .fixed(slug: "gpt-6-luna"))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.v2.backup.json")), old)
        }
    }

    func testAmbiguousUnknownAndDuplicateFoldersAreAtomic() async throws {
        try await fixture { root, defaults, file in
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            let folder = root.appendingPathComponent("documents")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let paths = [folder.path, "", "", ""]
            XCTAssertFalse(store.updateAccountPaths(paths))
            try Data().write(to: folder.appendingPathComponent("auth.json"))
            try Data().write(to: folder.appendingPathComponent(".credentials.json"))
            XCTAssertFalse(store.updateAccountPaths(paths))
            XCTAssertTrue(store.registerAccountPaths(paths, choices: [folder.path: .claude]))
            let saved = try Data(contentsOf: file.fileURL)
            let link = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
            XCTAssertFalse(store.updateAccountPaths([folder.path, link.path, "", ""]))
            XCTAssertEqual(try Data(contentsOf: file.fileURL), saved)
            XCTAssertEqual(store.accountConfigs[0].provider, .claude)
            XCTAssertEqual(store.accountPaths, paths)
        }
    }

    func testVisibilityPlacementAndReplacementInvalidateOnlyChangedConnection() async throws {
        try await fixture { root, defaults, file in
            let homes = [".codex", ".claude", ".codex-work"].map { root.appendingPathComponent($0) }
            for home in homes { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file,
                                         quotaDatabaseURL: root.appendingPathComponent("quota.sqlite"))
            XCTAssertTrue(store.updateAccountPaths(["", homes[0].path, homes[1].path, ""]))
            let previous = store.slots
            let states = AccountStore(configs: store.accountConfigs, preferencesStore: store).states
            XCTAssertEqual(QuotaClusterView.splitVisibleAccounts(store.visibleAccounts(states), side: .left).map(\.id), ["C2", "C3"])
            XCTAssertTrue(store.accountConfigs[1].provider.capabilities.windowAnchorPing)
            XCTAssertFalse(store.accountConfigs[2].provider.capabilities.resetCredits)
            XCTAssertTrue(store.accountConfigs[2].provider.capabilities.loginExpiry)
            store.updateEnabledAccountIDs(["C2"])
            XCTAssertEqual(store.monitoredAccounts.map(\.id), ["C2"])
            store.updateAccountDisplayNames(["C2": "업무"])
            store.updateQuotaSnapshot(for: homes[0], snapshot: .init(usedPercent: 15, lastUpdated: Date()))
            XCTAssertTrue(store.updateAccountPaths(["", homes[2].path, homes[1].path, ""]))
            await store.waitForCacheIO()
            XCTAssertNil(store.quotaSnapshot(for: homes[0]))
            XCTAssertNotEqual(previous[1].connection?.id, store.slots[1].connection?.id)
            XCTAssertEqual(previous[2].connection?.id, store.slots[2].connection?.id)
            XCTAssertNil(store.accountDisplayNames["C2"])
            XCTAssertEqual(store.accountConfigs.filter(\.isConfigured).count, 2)
        }
    }

    func testMissingCLIAllowsSavingAndRefreshRecoversWithCorrectSlot() async throws {
        try await fixture { root, defaults, file in
            let home = root.appendingPathComponent(".claude")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let model = AccountSetupModel { AccountState(id: $0.id, status: .codexNotFound, provider: .claude) }
            model.path = home.path
            await model.checkConnection()
            XCTAssertTrue(model.canFinish)
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(store.registerAccount(path: try XCTUnwrap(model.registrationPath())), "C1")
            let expiry = Date().addingTimeInterval(8000)
            let accounts = AccountStore(configs: store.accountConfigs, preferencesStore: store) { _ in
                var state = AccountState(id: "other", status: .normal, provider: .claude)
                state.loginExpiresAt = expiry
                return state
            }
            await accounts.refreshAll()
            XCTAssertEqual(accounts.state(for: "C1")?.loginExpiresAt, expiry)
            XCTAssertEqual(accounts.state(for: "C1")?.status, .normal)
        }
    }

    func testUnknownIdentityDoesNotInheritCachedQuota() async throws {
        try await fixture { root, defaults, file in
            try Data().write(to: root.appendingPathComponent("auth.json"))
            let preferences = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertTrue(preferences.updateAccountPaths([root.path, "", "", ""]))
            preferences.updateQuotaSnapshot(for: root, snapshot: .init(usedPercent: 90,
                resetAt: Date().addingTimeInterval(800), lastUpdated: Date(), email: "old@example.org"))
            let accounts = AccountStore(configs: preferences.accountConfigs, preferencesStore: preferences) {
                AccountState(id: $0.id, status: .timeout)
            }
            await accounts.refreshAll()
            XCTAssertNil(accounts.state(for: "C1")?.email)
            XCTAssertNil(accounts.state(for: "C1")?.primaryUsedPercent)
        }
    }

    func testCatalogInvalidationAndLegacyDisplayRange() async throws {
        try await fixture { root, _, _ in
            let cache = ModelCatalogCache(directory: root)
            let executable = root.appendingPathComponent("codex")
            try Data("test".utf8).write(to: executable)
            cache.register(executable, version: "1.0")
            cache.save(Data(#"{"models":[{"slug":"gpt-6-luna"}]}"#.utf8), executable: executable)
            XCTAssertNotNil(cache.models(for: executable))
            cache.register(executable, version: "1.1")
            XCTAssertNil(cache.models(for: executable))
            let options = try JSONDecoder().decode(TokenUsageOptions.self, from: Data(#"{"retentionMonths":6}"#.utf8))
            XCTAssertEqual(options.displayRangeMonths, 6)
            XCTAssertTrue(String(decoding: try JSONEncoder().encode(options), as: UTF8.self).contains("displayRangeMonths"))
        }
    }

    func testQuotaReportsHandleSingleModelAndExplicitNoLimit() throws {
        let now = Date(timeIntervalSince1970: 1793152800)
        let text = "Current week (Fable): 2% used · resets Oct 31 at 7pm (Asia/Seoul)"
        let rates = try ClaudeUsageQuery.decode(text: text, now: now)
        XCTAssertEqual(rates["model:Fable"]?["used_percentage"], 2)
        var state = AccountState(id: "C1", secondaryUsedPercent: 18, status: .normal)
        guard case .windows(let windows) = state.quotaReport else { return XCTFail("주간 구간 필요") }
        XCTAssertEqual(windows.map(\.id), ["secondary"])
        state.secondaryUsedPercent = nil
        XCTAssertEqual(state.quotaReport, .unavailable)
        state.hasNoFixedLimit = true
        XCTAssertEqual(state.quotaReport, .unlimited)
        XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: "invalid", now: now))
    }

    func testPingSelectionAndExplicitHomeScope() {
        let catalog = ["gpt-5.9-luna", "gpt-5.10-luna", "gpt-9"]
        XCTAssertEqual(PingModelResolver.resolve(.automatic, catalog: catalog), "gpt-5.10-luna")
        XCTAssertEqual(PingModelResolver.resolve(.fixed(slug: "gpt-9"), catalog: catalog), "gpt-9")
        XCTAssertNil(PingModelResolver.resolve(.automatic, catalog: ["gpt-9"]))
        XCTAssertNil(PingModelResolver.resolve(.fixed(slug: "missing"), catalog: catalog))
        let home = URL(fileURLWithPath: "/fixture")
        let suggestions = ProviderRegistry.suggestions(home: home,
            environment: ["CODEX_HOME": "/codex", "CLAUDE_CONFIG_DIR": "/claude"], excluding: ["/codex"])
        XCTAssertEqual(suggestions, ["/fixture/.codex", "/fixture/.claude", "/claude"])
    }
}
