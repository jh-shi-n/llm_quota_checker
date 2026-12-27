import SQLite3
@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import ProviderCodex
@testable import ProviderClaude
@testable import QuotaFeatures
@testable import QuotaUI
import Foundation
import XCTest

@MainActor
final class ConnectionFoundationTests: XCTestCase {

    func testVerifiedWeeklyOnlyReplacesFiveHourValuesAndEvidencePerConnection() async throws {
        try await fixture { root, defaults, file in
            let providers = [ProviderID.codex, .claude, .antigravity]
            let slots = providers.enumerated().map { index, provider in
                Slot(index: index + 1, connection: Connection(
                    folderPath: root.appendingPathComponent(provider.rawValue).path, provider: provider))
            } + [Slot(index: 4)]
            let settings = AppPreferencesPayload(accountPaths: slots.map(\.path), enabledAccountIDs: ["C1", "C2", "C3"],
                accountDisplayOrder: AccountConfig.stableAccountIDs, refreshIntervalMinutes: 5,
                resetReminderMinutes: 5, activityNotificationDurationSeconds: 3,
                showAccountLabels: false, launchAtLogin: false)
            try file.saveV3(settings: settings, history: InstallationHistory(hasRegisteredAccount: true),
                            removed: false, slots: slots)
            let url = root.appendingPathComponent("app.sqlite")
            let database = SQLiteQuotaSnapshotStore(database: AppDatabase(url: url))
            let prefs = PreferencesStore(userDefaults: defaults, configurationFile: file, quotaStore: database)
            let short = Date().addingTimeInterval(3600)
            let week = Date().addingTimeInterval(86_400)
            actor Samples {
                var counts = [String: Int]()
                func next(_ id: String) -> Int {
                    counts[id, default: 0] += 1
                    return counts[id]!
                }
            }
            let samples = Samples()
            let store = AccountSnapshotStore(configs: prefs.accountConfigs, preferencesStore: prefs) { config in
                let index = await samples.next(config.id)
                let dual = index <= 2
                var state = AccountSnapshot(id: config.id, email: "test@example.invalid",
                    planType: config.provider == .antigravity ? nil : "server-plan",
                    primaryUsedPercent: dual ? 12 : index == 6 ? 0 : nil, secondaryUsedPercent: dual ? 17 : 19,
                    primaryResetAt: dual ? short : nil, secondaryResetAt: week,
                    primaryWindowMinutes: dual || index == 6 ? 300 : nil, secondaryWindowMinutes: 10080,
                    lastUpdated: Date(), status: index == 3 ? .timeout : .normal, provider: config.provider)
                state.ambiguousPingQuota = index == 4
                return state
            }
            await store.waitForInitialCache()
            let ids = ["C1", "C2", "C3"]
            for id in ids {
                for _ in 0..<2 { await store.refresh(accountID: id, forceFresh: true) }
            }
            await prefs.waitForCacheIO()
            let initial = try database.load()
            XCTAssertEqual(initial.count, 3)
            for (index, id) in ids.enumerated() {
                let key = try XCTUnwrap(prefs.connectionIDs[id])
                let dual = try XCTUnwrap(initial[key])
                XCTAssertEqual(dual.provider, providers[index])
                XCTAssertEqual(dual.primaryWindowMinutes, 300)
                XCTAssertEqual(dual.secondaryWindowMinutes, 10080)
                XCTAssertEqual(dual.primaryResetAt, short)
                XCTAssertEqual(dual.secondaryResetAt, week)
                XCTAssertEqual(dual.primaryUsedPercent, 12)
                XCTAssertNotNil(dual.primaryResetEvidence)
                await store.refresh(accountID: id, forceFresh: true)
                await prefs.waitForCacheIO()
                XCTAssertEqual(try database.load()[key], dual, "A timeout is not a weekly-only response")
                await store.refresh(accountID: id, forceFresh: true)
                await prefs.waitForCacheIO()
                XCTAssertFalse(try XCTUnwrap(store.state(for: id)).hasPingBalance)
                XCTAssertEqual(try database.load()[key], dual, "An invalid 5h row cannot clear valid history")
                let before = try database.load()
                await store.refresh(accountID: id, forceFresh: true)
                await prefs.waitForCacheIO()
                let reopened = AppDatabase(url: url)
                reopened.configure(slots: slots)
                let rows = try SQLiteQuotaSnapshotStore(database: reopened).load()
                XCTAssertEqual(before.filter { $0.key != key }, rows.filter { $0.key != key })
                let weekly = try XCTUnwrap(rows[key])
                XCTAssertNil(weekly.primaryUsedPercent)
                XCTAssertNil(weekly.primaryRemainingPercent)
                XCTAssertNil(weekly.primaryWindowMinutes)
                XCTAssertNil(weekly.primaryResetAt)
                XCTAssertNil(weekly.primaryResetEvidence)
                XCTAssertEqual(weekly.secondaryResetAt, week)
                XCTAssertEqual(weekly.secondaryWindowMinutes, 10080)
                XCTAssertEqual(weekly.secondaryUsedPercent, 19)
                XCTAssertEqual(weekly.planType, providers[index] == .antigravity ? nil : "server-plan")
                await store.refresh(accountID: id, forceFresh: true)
                await prefs.waitForCacheIO()
                let undated = try XCTUnwrap(database.load()[key])
                XCTAssertEqual(undated.primaryWindowMinutes, 300)
                XCTAssertEqual(undated.primaryRemainingPercent, 100)
                XCTAssertNil(undated.primaryResetAt)
                XCTAssertNil(undated.primaryResetEvidence)
                XCTAssertEqual(undated.secondaryResetAt, week)
            }
            XCTAssertNil(prefs.cacheError)
            await store.shutdown()
        }
    }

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

    private func execute(_ url: URL, _ sql: String) throws -> Int {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW || result == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func testRegisteredCachesMigrateOnceAndCannotReturnAfterReconnection() async throws {
        try await fixture { root, defaults, file in
            let home = root.appendingPathComponent("account")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data().write(to: home.appendingPathComponent("auth.json"))
            let previous = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(previous.registerAccount(path: home.path), "C1")
            let id = try XCTUnwrap(previous.connectionIDs["C1"])
            let old = root.appendingPathComponent("token-usage.sqlite")
            let url = root.appendingPathComponent("app.sqlite")
            let legacy = SQLiteQuotaSnapshotStore(databaseURL: old)
            try legacy.save([home.path: StoredQuota(usedPercent: 18, lastUpdated: Date()),
                             "/unregistered": StoredQuota(usedPercent: 92, lastUpdated: Date())])
            let usage = try AccountTokenUsage(result: .object(["summary": .object(["lifetimeTokens": .number(42)])]))
            try SQLiteAccountTokenUsageStore(databaseURL: old).save(usage, home: home.path)
            for table in ["quota_snapshots", "token_usage"] {
                _ = try execute(old, "ALTER TABLE \(table) RENAME COLUMN connection_id TO home_identity")
                _ = try execute(old, "ALTER TABLE \(table) RENAME COLUMN observed_at TO updated_at")
            }
            _ = try execute(old, "ALTER TABLE token_usage RENAME TO account_token_usage_snapshots")
            let database = AppDatabase(url: url)
            let quota = SQLiteQuotaSnapshotStore(database: database)
            let tokens = SQLiteAccountTokenUsageStore(database: database)
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file, quotaStore: quota)
            let checkFolder = try checkAccountFolder(home)
            defer { checkFolder() }
            await store.waitForCacheIO()
            XCTAssertNil(store.cacheError)
            XCTAssertEqual(store.quotaSnapshot(for: home)?.usedPercent, 18)
            XCTAssertEqual(try quota.load().keys.sorted(), [id])
            XCTAssertEqual(try tokens.load(home: id)?.lifetimeTokens, 42)
            XCTAssertEqual(try execute(old, "SELECT count(*) FROM quota_snapshots"), 2)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file.fileURL)) as? [String: Any])
            for group in ["refresh", "display", "resetTime", "notifications", "installation", "app"] {
                XCTAssertNotNil(record[group] as? [String: Any])
            }
            XCTAssertTrue(store.updateAccountPaths(["", "", "", ""]))
            await store.waitForCacheIO()
            try tokens.cleanup(homes: [])
            XCTAssertEqual(store.registerAccount(path: home.path), "C1")
            XCTAssertNotEqual(store.connectionIDs["C1"], id)
            await store.waitForCacheIO()
            let reopened = AppDatabase(url: url)
            reopened.configure(slots: store.slots)
            XCTAssertTrue(try SQLiteQuotaSnapshotStore(database: reopened).load().isEmpty)
            XCTAssertNil(try SQLiteAccountTokenUsageStore(database: reopened).load(home: id))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["auth.json"])
        }
    }

    func testEvidenceAndScanOffsetsExpireWithTheirConnections() async throws {
        try await fixture { root, _, _ in
            let database = AppDatabase(url: root.appendingPathComponent("app.sqlite"))
            let connection = Connection(folderPath: root.path, provider: .claude)
            database.configure(slots: [Slot(index: 1, connection: connection)])
            let key = connection.id.uuidString
            let quota = SQLiteQuotaSnapshotStore(database: database)
            let tokens = SQLiteAccountTokenUsageStore(database: database)
            let now = Date()
            let evidence = ResetTimeEvidence(resetAt: now.addingTimeInterval(120), observedAt: now)
            let model = QuotaWindow(id: "model:test", kind: .model, remaining: 7, resetAt: evidence.resetAt, minutes: 10080)
            try quota.save([key: StoredQuota(usedPercent: 10, resetAt: evidence.resetAt, lastUpdated: now,
                                            primaryResetEvidence: evidence, additionalWindows: [model], provider: .claude)])
            XCTAssertEqual(try quota.load()[key]?.additionalWindows, [model])
            XCTAssertEqual(try execute(database.url, "SELECT count(*) FROM reset_evidence"), 2)
            let restored = try XCTUnwrap(quota.load()[key])
            XCTAssertTrue(restored.primaryResetEvidence?.matches(evidence.resetAt) == true)
            XCTAssertTrue(restored.modelResetEvidence?[model.id]?.matches(model.resetAt) == true)
            XCTAssertEqual(try execute(database.url, "SELECT instr(CAST(snapshot AS TEXT), 'ResetEvidence') FROM quota_snapshots"), 0)
            try quota.cleanup(registeredPaths: [key], now: evidence.resetAt)
            XCTAssertNil(try quota.load()[key]?.primaryResetEvidence)
            XCTAssertNil(try quota.load()[key]?.modelResetEvidence)
            let value = StoredQuota(lastUpdated: now, modelResetEvidence: [model.id: evidence], additionalWindows: [model])
            try quota.save([key: value])
            XCTAssertTrue(try quota.load()[key]?.modelResetEvidence?[model.id]?.matches(model.resetAt) == true)
            try quota.remove(path: key)
            XCTAssertEqual(try execute(database.url, "SELECT count(*) FROM reset_evidence"), 0)
            try quota.save([key: value])
            try quota.cleanup(registeredPaths: [])
            XCTAssertEqual(try execute(database.url, "SELECT count(*) FROM reset_evidence"), 0)
            var usage = try AccountTokenUsage(result: .object(["summary": .object([:])]), source: .claudeLocal)
            usage.scanOffsets = ["42-123": 741, "42-124": 9]
            try tokens.save(usage, home: key)
            XCTAssertEqual(try execute(database.url, "SELECT sum(offset) FROM scan_cursors"), 750)
            usage.scanOffsets["42-124"] = nil
            try tokens.save(usage, home: key)
            XCTAssertEqual(try execute(database.url, "SELECT count(*) FROM scan_cursors"), 1)
            try tokens.remove(home: key)
            XCTAssertEqual(try execute(database.url, "SELECT count(*) FROM scan_cursors"), 0)
        }
    }

    func testDifferentConnectionWithSameEmailAndSlotCannotReuseResults() {
        var current = AccountState(id: "C2", email: "test@example.test", status: .normal)
        current.connectionID = UUID()
        var stale = current
        stale.connectionID = UUID()
        XCTAssertFalse(current.acceptsIdentity(of: stale))
        XCTAssertTrue(current.acceptsIdentity(of: current))
    }

    func testNotchUsesMostConsumedModelAndPreservesRawNewTier() {
        var state = AccountState(id: "C1", planType: "Example-Tier", primaryUsedPercent: 10,
                                 secondaryUsedPercent: 45, status: .normal, provider: .claude)
        state.additionalWindows = [.init(id: "model:Fable", kind: .model, remaining: 12, resetAt: nil, minutes: 10080)]
        XCTAssertEqual(QuotaDonutPresentation(account: state).centerPercent, 90)
        XCTAssertEqual(QuotaDonutPresentation(account: state).ringPercent, 12)
        state.primaryUsedPercent = nil
        XCTAssertEqual(QuotaDonutPresentation(account: state).centerPercent, 55)
        XCTAssertEqual(QuotaDonutPresentation(account: state).ringPercent, 12)
        XCTAssertEqual(state.planTier.displayName, "Example-Tier")
        XCTAssertEqual(state.planTier.rank, .unknown)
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
            let checkMigration = try checkAccountFolder(home)
            let first = PreferencesStore(userDefaults: defaults, configurationFile: file)
            let connection = try XCTUnwrap(first.slots[1].connection)
            XCTAssertEqual(connection.provider, .claude)
            XCTAssertEqual(connection.displayName, "업무")
            XCTAssertTrue(connection.isVisible)
            XCTAssertEqual(first.accountDisplayOrder, legacy.accountDisplayOrder)
            XCTAssertEqual(try file.read()?.schemaVersion, 3)
            checkMigration()
            try Data().write(to: home.appendingPathComponent("auth.json"))
            let checkFolder = try checkAccountFolder(home)
            defer { checkFolder() }
            first.updatePingModel("gpt-6-luna")
            let next = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(next.slots[1].connection, connection)
            XCTAssertEqual(next.accountConfigs[1].provider, .claude)
            XCTAssertEqual(next.pingModel, .fixed(slug: "gpt-6-luna"))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.v2.backup.json")), old)
        }
    }

    func testLegacyRemovedPathsDoNotReopenSetupOrLosePingChoices() async throws {
        try await fixture { _, defaults, file in
            let settings = AppPreferencesPayload(accountPaths: ["", "", "", ""], enabledAccountIDs: [],
                accountDisplayOrder: ["C4", "C1", "C3", "C2"], refreshIntervalMinutes: 5, resetReminderMinutes: 5,
                activityNotificationDurationSeconds: 3, showAccountLabels: true, launchAtLogin: false,
                automaticResetPingEnabled: true, automaticPingProviders: ["antigravity"])
            let history = InstallationHistory(hasRegisteredAccount: true)
            let v2 = AppConfigurationDocument(installation: history, settings: settings, accountPathsWereRemoved: true)
            try JSONEncoder().encode(v2).write(to: file.fileURL)
            for _ in 0..<2 {
                let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
                XCTAssertFalse(store.requiresAccountSetup)
                XCTAssertTrue(store.accountPathsWereRemoved)
                XCTAssertTrue(store.automaticPingEnabled(for: .codex))
                XCTAssertTrue(store.automaticPingEnabled(for: .antigravity))
                XCTAssertFalse(store.automaticPingEnabled(for: .claude))
            }
        }
    }

    func testLegacyAmbiguousAndMissingHomesRemainPendingUntilSelected() async throws {
        try await fixture { root, defaults, file in
            let home = root.appendingPathComponent("mixed")
            let unavailable = root.appendingPathComponent(".codex-unmounted")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            for name in ["auth.json", ".credentials.json"] { try Data().write(to: home.appendingPathComponent(name)) }
            let paths = [home.path, "", unavailable.path, ""]
            defaults.set(paths, forKey: PreferenceKeys.accountPaths)
            defaults.set(["C1": "work", "C3": "drive"], forKey: PreferenceKeys.accountDisplayNames)
            defaults.set(["C3", "C1", "C4", "C2"], forKey: PreferenceKeys.accountDisplayOrder)
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertNil(store.persistenceError)
            XCTAssertEqual(store.accountPaths, paths)
            XCTAssertTrue(store.connectionIDs.isEmpty)
            XCTAssertFalse(store.accountConfigs.contains(where: \.isConfigured))
            store.updateRefreshInterval(minutes: 17)
            let next = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(next.accountPaths, paths)
            XCTAssertTrue(next.connectionIDs.isEmpty)
            XCTAssertEqual(next.accountDisplayNames, ["C1": "work", "C3": "drive"])
            XCTAssertEqual(next.accountDisplayOrder, ["C3", "C1", "C4", "C2"])
            XCTAssertTrue(next.registerAccountPaths(paths, choices: [home.path: .claude]))
            let restored = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(restored.accountConfigs[0].provider, .claude)
            XCTAssertEqual(restored.connectionIDs.keys.sorted(), ["C1"])
            XCTAssertEqual(restored.accountDisplayNames["C1"], "work")
            XCTAssertEqual(restored.accountPaths, paths)
            XCTAssertFalse(restored.registerAccountPaths(paths, choices: [unavailable.path: .codex]))
            XCTAssertTrue(restored.updateAccountPaths(["", "", "", ""]))
            XCTAssertTrue(PreferencesStore(userDefaults: defaults, configurationFile: file).accountPathsWereRemoved)
        }
    }

    func testImmediateLegacyConfirmationRestoresSameProviderOnce() async throws {
        try await fixture { root, defaults, file in
            for name in ["auth.json", ".credentials.json"] { try Data().write(to: root.appendingPathComponent(name)) }
            defaults.set([root.path, "", "", ""], forKey: PreferenceKeys.accountPaths)
            let value = StoredQuota(usedPercent: 17, lastUpdated: Date(), provider: .claude)
            defaults.set(try JSONEncoder().encode([root.path: value]), forKey: PreferenceKeys.lastSuccessfulQuotaSnapshots)
            let cache = SQLiteQuotaSnapshotStore(databaseURL: root.appendingPathComponent("quota.sqlite"))
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file, quotaStore: cache)
            XCTAssertTrue(store.hasPendingConnections)
            XCTAssertEqual(store.registerAccount(path: root.path, provider: .claude), "C1")
            await store.waitForCacheIO()
            XCTAssertEqual(store.quotaSnapshot(for: root), value)
            XCTAssertNil(defaults.data(forKey: PreferenceKeys.lastSuccessfulQuotaSnapshots))
            let key = try XCTUnwrap(store.connectionIDs["C1"])
            XCTAssertEqual(try cache.load(), [key: value])
        }
    }

    func testPendingMigrationNeverAssignsAnotherProvidersSnapshot() async throws {
        try await fixture { root, defaults, file in
            let home = root.appendingPathComponent("mixed")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            for name in ["auth.json", ".credentials.json"] { try Data().write(to: home.appendingPathComponent(name)) }
            let paths = [home.path, "", "", ""]
            defaults.set(paths, forKey: PreferenceKeys.accountPaths)
            let bytes = try JSONEncoder().encode([home.path: StoredQuota(usedPercent: 91, lastUpdated: Date(), provider: .codex)])
            defaults.set(bytes, forKey: PreferenceKeys.lastSuccessfulQuotaSnapshots)
            let cache = SQLiteQuotaSnapshotStore(databaseURL: root.appendingPathComponent("quota.sqlite"))
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file, quotaStore: cache)
            await store.waitForCacheIO()
            XCTAssertTrue(store.hasPendingConnections)
            XCTAssertNil(store.quotaSnapshot(for: home))
            XCTAssertEqual(defaults.data(forKey: PreferenceKeys.lastSuccessfulQuotaSnapshots), bytes)
            XCTAssertEqual(store.registerAccount(path: home.path, provider: .claude), "C1")
            await store.waitForCacheIO()
            XCTAssertNil(store.quotaSnapshot(for: home))
            XCTAssertTrue(try cache.load().isEmpty)
            XCTAssertFalse(store.hasPendingConnections)
        }
    }

    func testDowngradeRestoresOmittedPrecisionOnlyForTheSameConnection() async throws {
        try await fixture { root, defaults, file in
            let home = root.appendingPathComponent(".codex")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(store.registerAccount(path: home.path), "C1")
            store.updateQuotaDecimalPlaces(2, for: "C1")
            store.updateQuotaDecimalPlaces(1, for: "C3")
            store.updateAccountDisplayOrder(["C3", "C2", "C1", "C4"])
            let original = try Data(contentsOf: file.fileURL)
            XCTAssertEqual(try file.read()?.settings?.quotaDecimalPlaces, ["C1": 2, "C3": 1])
            XCTAssertEqual(try Data(contentsOf: file.fileURL), original)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            var slots = try XCTUnwrap(json["slots"] as? [[String: Any]])
            for i in slots.indices { slots[i]["quotaDecimalPlaces"] = nil }
            json["slots"] = slots
            try JSONSerialization.data(withJSONObject: json).write(to: file.fileURL)
            let restored = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(restored.quotaDecimalPlaces, ["C1": 2, "C3": 1])
            XCTAssertEqual(restored.accountDisplayOrder, ["C3", "C2", "C1", "C4"])
            var replacement = try XCTUnwrap(slots[2]["connection"] as? [String: Any])
            replacement["id"] = UUID().uuidString
            slots[2]["connection"] = replacement
            json["slots"] = slots
            try JSONSerialization.data(withJSONObject: json).write(to: file.fileURL)
            let next = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertNil(next.quotaDecimalPlaces["C1"])
            next.updateQuotaDecimalPlaces(0, for: "C3")
            XCTAssertTrue(PreferencesStore(userDefaults: defaults, configurationFile: file).quotaDecimalPlaces.isEmpty)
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
            let checkFolder = try checkAccountFolder(folder)
            defer { checkFolder() }
            XCTAssertFalse(store.updateAccountPaths(paths))
            XCTAssertTrue(store.registerAccountPaths(paths, choices: [folder.path: .claude]))
            let saved = try Data(contentsOf: file.fileURL)
            let link = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
            XCTAssertFalse(store.updateAccountPaths([folder.path, link.path, "", ""]))
            XCTAssertNotNil(store.accountPathError)
            XCTAssertNil(store.persistenceError)
            XCTAssertNil(store.registerAccount(path: link.path, provider: .codex))
            XCTAssertNil(store.persistenceError)
            XCTAssertNotNil(store.accountPathError)
            XCTAssertEqual(try Data(contentsOf: file.fileURL), saved)
            XCTAssertEqual(store.accountConfigs[0].provider, .claude)
            XCTAssertEqual(store.accountPaths, paths)
        }
    }

    func testVisibilityPlacementAndReplacementInvalidateOnlyChangedConnection() async throws {
        try await fixture { root, defaults, file in
            let homes = [".codex", ".claude", ".codex-work"].map { root.appendingPathComponent($0) }
            for home in homes { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
            let checks = try homes.map { try checkAccountFolder($0) }
            defer { checks.forEach { $0() } }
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
            let checkFolder = try checkAccountFolder(home)
            defer { checkFolder() }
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

    func testSettingsReadsBundledModelsOnceWithoutAccountOrPing() async throws {
        try await fixture { root, _, _ in
            let executable = root.appendingPathComponent("codex")
            let log = root.appendingPathComponent("commands")
            let script = """
            #!/bin/sh
            echo "$*" >> "\(log.path)"
            if [ "$1" = "--version" ]; then echo 'codex-cli 1.2.3'; exit 0; fi
            [ "$*" = "debug models --bundled" ] && [ ! -e "$CODEX_HOME/auth.json" ] || exit 1
            echo '{"models":[{"slug":"gpt-6-luna"},{"slug":"gpt-6-luna"},{"slug":"bad id"}]}'
            """
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let runner = UsageWindowProbeLiveProcessRunner(catalogCache: ModelCatalogCache(directory: root))
            let locator = CodexLocator(pathEnvironment: "", candidatePaths: [executable],
                                       homeDirectory: root, loginShellPath: { nil })
            for _ in 0..<2 {
                let models = await runner.bundledModelSlugs(locator: locator)
                XCTAssertEqual(models, ["gpt-6-luna"])
            }
            XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "--version\ndebug models --bundled\n")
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

    func testPreflightFailureDoesNotAuthorizeSendingOnTimeoutOrAccountChange() {
        let account = AccountState(id: "C1", email: "a@example.com", status: .normal)
        var current = account
        func check(_ outcome: AccountStore.RefreshOutcome) -> UsageWindowProbePresentationResult? {
            AccountDashboardDefaults.probePreflightFailure(expected: account, current: current,
                                                          outcome: outcome, cancelled: false)
        }
        XCTAssertNil(check(.succeeded(applied: true)))
        XCTAssertEqual(check(.superseded)?.result.failureCategory, .processFailure)
        XCTAssertEqual(AccountDashboardDefaults.probePreflightFailure(
            expected: account, current: account, outcome: .superseded, cancelled: true)?.result.isCancelled, true)
        current.email = "b@example.com"
        XCTAssertEqual(check(.succeeded(applied: true))?.result.failureCategory, .authenticationFailure)
        current.email = nil
        for (status, category) in [(AccountStatus.timeout, UsageWindowProbeFailureCategory.timeout),
                                    (.error, .processFailure), (.loginRequired, .authenticationFailure),
                                    (.codexNotFound, .executableUnavailable)] {
            current.status = status
            XCTAssertEqual(check(.failed)?.result.failureCategory, category)
        }
        current.configurationGeneration += 1
        XCTAssertEqual(check(.failed)?.isCurrentAccount, false)
    }

    func testUnknownProviderDoesNotFallBackToCodexOrOverwriteSettings() async throws {
        try await fixture { root, defaults, file in
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            try Data().write(to: root.appendingPathComponent("auth.json"))
            XCTAssertEqual(store.registerAccount(path: root.path), "C1")
            let json = try String(contentsOf: file.fileURL, encoding: .utf8)
            let changed = json.replacingOccurrences(of: #""codex""#, with: #""future-service""#)
            XCTAssertNotEqual(changed, json)
            try Data(changed.utf8).write(to: file.fileURL)
            let next = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertTrue(next.settingsLoadFailed)
            next.updateRefreshInterval(minutes: 8)
            XCTAssertEqual(try String(contentsOf: file.fileURL, encoding: .utf8), changed)
        }
    }

    func testSettingsRoundTripCarriesRegistrationAndRemoval() async throws {
        try await fixture { root, defaults, file in
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            store.updateRefreshInterval(minutes: 13)
            var payload = try XCTUnwrap(file.read()?.settings)
            payload.accountPaths[0] = root.appendingPathComponent(".codex").path
            try file.saveSettings(payload)
            let first = try XCTUnwrap(file.read()?.installation)
            XCTAssertTrue(first.hasRegisteredAccount)
            payload.accountPaths[0] = ""
            try file.saveSettings(payload)
            XCTAssertEqual(try file.read()?.accountPathsWereRemoved, true)
            payload.accountPaths[0] = root.path
            try file.saveSettings(payload)
            XCTAssertEqual(try file.read()?.accountPathsWereRemoved, false)
            XCTAssertEqual(try file.read()?.installation, first)
        }
    }

    func testFolderHintsAndQuotaMessages() async throws {
        try await fixture { home, defaults, file in
            let link = home.appendingPathComponent(".claude-alias")
            let folder = home.appendingPathComponent("empty")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertEqual(store.registerAccount(path: link.path), "C1")
            XCTAssertEqual(store.accountConfigs[0].provider, .claude)
            XCTAssertTrue(ProviderRegistry.suggestions(home: home, environment: ["CODEX_HOME": "~/work"],
                excluding: ["~/.codex", "~/.claude"]).contains(home.appendingPathComponent("work").path))
        }
        XCTAssertEqual(AccountQuotaSection.modelTitle("Fable"), "Fable · 주간")
        XCTAssertEqual(AccountQuotaSection.modelTitle("model:Fable"), "Fable · 주간")
        XCTAssertEqual(AccountQuotaSection.unavailableText(for: .init(id: "C1", status: .loginRequired)), "로그인이 필요합니다.")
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

    func testLinkedSessionOptInAndRollbackBackup() async throws {
        try await fixture { root, defaults, file in
            let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertFalse(store.linkedSessions)
            store.updateLinkedSessions(true)
            let restored = PreferencesStore(userDefaults: defaults, configurationFile: file)
            XCTAssertTrue(restored.linkedSessions)
            let before = try Data(contentsOf: file.fileURL)
            let settings = try XCTUnwrap(file.read()?.settings)
            let history = InstallationHistory(hasRegisteredAccount: true, firstAccountRegisteredAt: Date())
            var slots = restored.slots
            slots[0].connection = Connection(folderPath: root.path, provider: .antigravity)
            try file.saveV3(settings: settings, history: history, removed: false, slots: slots)
            XCTAssertEqual(try file.read()?.slots?.first?.connection?.provider, .antigravity)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("config.pre-0.8.backup.json")), before)
            try before.write(to: file.fileURL, options: .atomic)
            XCTAssertEqual(try file.read()?.settings, settings)
        }
    }
}
