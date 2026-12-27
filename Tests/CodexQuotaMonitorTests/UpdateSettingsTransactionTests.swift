import Foundation
import XCTest
@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import QuotaFeatures

@MainActor
final class UpdateSettingsTransactionTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let live: AppConfigurationFile
        let state: URL
        let nonce: String
        let transaction: UpdateSettingsTransaction
        let target: URL

        func outcome(_ status: String, nonce: String? = nil, version: String = "0.9.0") throws {
            let result: [String: Any] = ["status": status, "version": version, "code": status == "success" ? 0 : 5,
                                         "occurrenceID": nonce ?? self.nonce]
            try JSONSerialization.data(withJSONObject: result).write(to: state.appendingPathComponent("result.json"))
        }
    }

    private func fixture() throws -> Fixture {
        let name = "UpdateSettings." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let live = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        let state = root.appendingPathComponent("Updates")
        let target = root.appendingPathComponent("CodexQuotaChecker.app")
        let attempt = try AppUpdateState.begin(version: "0.9.0", target: target, directory: state)
        let transaction = UpdateSettingsTransaction(live: live, nonce: attempt.nonce, state: state, defaults: defaults)
        addTeardownBlock {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            try FileManager.default.removeItem(at: root)
        }
        return Fixture(root: root, defaults: defaults, live: live, state: state, nonce: attempt.nonce,
                       transaction: transaction, target: target)
    }

    private func seed(_ f: Fixture) throws -> Data {
        try Data().write(to: f.root.appendingPathComponent("auth.json"))
        let paths = [f.root.path, "", "", ""]
        let settings = AppPreferencesPayload(accountPaths: paths, enabledAccountIDs: ["C1"],
            accountDisplayOrder: ["C2", "C1", "C3", "C4"], refreshIntervalMinutes: 8, resetReminderMinutes: 5,
            activityNotificationDurationSeconds: 3, showAccountLabels: true, launchAtLogin: false)
        try f.live.saveSettings(settings)
        let host = PreferencesStore(userDefaults: f.defaults)
        XCTAssertTrue(host.updateAccountPaths(paths))
        return try Data(contentsOf: f.live.fileURL)
    }

    func testFailedLaunchAndStaleResultsLeaveLegacySettingsReadable() async throws {
        let f = try fixture()
        let original = try seed(f)
        let legacy = try XCTUnwrap(f.defaults.data(forKey: PreferenceKeys.settingsBundle))
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction)
        XCTAssertNil(store.persistenceError)
        try f.transaction.validate()
        XCTAssertEqual(try Data(contentsOf: f.transaction.backupFolder.appendingPathComponent("config.json")), original)
        XCTAssertEqual(try Data(contentsOf: f.transaction.backupFolder.appendingPathComponent("preferences.data")), legacy)
        for (status, nonce, version) in [("failed", f.nonce, "0.9.0"), ("success", UUID().uuidString, "0.9.0"),
                                          ("success", f.nonce, "0.8.3")] {
            try f.outcome(status, nonce: nonce, version: version)
            do {
                try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 1)
                XCTFail("Unconfirmed install committed")
            } catch {}
            XCTAssertEqual(try f.live.read()?.schemaVersion, 2)
            XCTAssertEqual(try Data(contentsOf: f.live.fileURL), original)
            XCTAssertEqual(f.defaults.data(forKey: PreferenceKeys.settingsBundle), legacy)
        }
        XCTAssertEqual(PreferencesStore(userDefaults: f.defaults).accountPaths, store.accountPaths)
    }

    func testAbortedUpdateDoesNotPruneHistoryOfAnExistingConnection() async throws {
        let f = try fixture()
        _ = try seed(f)
        let url = f.root.appendingPathComponent("app.sqlite")
        let original = Connection(folderPath: f.root.path, provider: .codex)
        let prior = AppDatabase(url: url)
        prior.configure(slots: [Slot(index: 1, connection: original)])
        let repository = SQLitePingHistoryStore(database: prior)
        var account = AccountSnapshot(id: "C1", email: "account@example.invalid", status: .normal)
        account.connectionID = original.id
        let launch = Date()
        let sent = try XCTUnwrap(StoredPing(account: account, result: .init(accountID: "C1", status: .success,
            startedAt: launch, completedAt: launch, executedAt: launch), refreshed: nil, primary: nil, secondary: nil))
        try repository.save(sent, for: original.id)
        let database = AppDatabase(url: url)
        let probes = UsageWindowProbeStore(repository: SQLitePingHistoryStore(database: database))
        let stage = PreferencesStore(services: DashboardServices(probes: probes), userDefaults: f.defaults,
            configurationFile: f.transaction, quotaStore: SQLiteQuotaSnapshotStore(database: database))
        XCTAssertNotEqual(stage.connectionIDs["C1"], original.id.uuidString)
        XCTAssertThrowsError(try stage.completeUpdateMigration())
        await stage.waitForCacheIO()
        await probes.waitForPersistence()
        XCTAssertNil(probes.notice(for: account))
        XCTAssertEqual(try repository.latest(for: original.id), sent)
        try f.transaction.validate()
        try f.outcome("failed")
        do {
            try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 1)
            XCTFail("Failed update unexpectedly committed")
        } catch {}
        XCTAssertThrowsError(try stage.completeUpdateMigration())
        await probes.waitForPersistence()
        XCTAssertEqual(try repository.latest(for: original.id), sent)
    }

    func testPingHistoryStaysDormantWhileStagingAndFollowsCommittedConnectionOnRelaunch() async throws {
        let f = try fixture()
        _ = try seed(f)
        let url = f.root.appendingPathComponent("app.sqlite")
        func open(_ settings: any SettingsRepository) -> PreferencesStore {
            let database = AppDatabase(url: url)
            let probes = UsageWindowProbeStore(repository: SQLitePingHistoryStore(database: database))
            return PreferencesStore(services: DashboardServices(probes: probes), userDefaults: f.defaults,
                configurationFile: settings, quotaStore: SQLiteQuotaSnapshotStore(database: database))
        }
        let stage = open(f.transaction)
        let probes = stage.services.probes
        await stage.waitForCacheIO()
        await probes.waitForPersistence()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let id = try XCTUnwrap(stage.accountConfigs.first { $0.id == "C1" }?.connectionID)
        try f.transaction.validate()
        try f.outcome("success")
        try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 1)
        try stage.completeUpdateMigration()
        await stage.waitForCacheIO()
        await probes.waitForPersistence()
        var account = AccountSnapshot(id: "C1", email: "account@example.invalid", status: .normal)
        account.connectionID = id
        let sent = Date()
        await probes.start(for: account) { state in
            .init(result: .init(accountID: state.id, status: .success, startedAt: sent, completedAt: Date(), executedAt: sent))
        }?.value
        await probes.waitForPersistence()
        XCTAssertNil(probes.notice(for: account))
        let reloaded = open(f.live)
        await reloaded.waitForCacheIO()
        await reloaded.services.probes.waitForPersistence()
        await reloaded.services.probes.loadHistory(for: account)
        XCTAssertEqual(reloaded.accountConfigs.first { $0.id == "C1" }?.connectionID, id)
        XCTAssertEqual(reloaded.services.probes.lastStartedAt(for: account), sent)
        account.email = "other@example.invalid"
        XCTAssertNil(reloaded.services.probes.presentation(for: account))
    }

    func testConfirmedInstallCommitsPreparedUUIDAndDefersDatabaseUntilThen() async throws {
        let f = try fixture()
        let original = try seed(f)
        let database = f.root.appendingPathComponent("app.sqlite")
        let quota = SQLiteQuotaSnapshotStore(database: AppDatabase(url: database))
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction, quotaStore: quota)
        await store.waitForCacheIO()
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        let id = try XCTUnwrap(store.connectionIDs["C1"])
        try f.transaction.validate()
        try f.outcome("success")
        try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 1)
        try store.completeUpdateMigration()
        await store.waitForCacheIO()
        XCTAssertEqual(try f.live.read()?.slots?.first?.connection?.id.uuidString, id)
        XCTAssertEqual(try Data(contentsOf: f.root.appendingPathComponent("config.v2.backup.json")), original)
        XCTAssertNil(f.defaults.data(forKey: PreferenceKeys.settingsBundle))
        XCTAssertTrue(FileManager.default.fileExists(atPath: database.path))
        store.updateRefreshInterval(minutes: 13)
        XCTAssertEqual(try f.live.read()?.settings?.refreshIntervalMinutes, 13)
    }

    func testExternalEditAfterReadinessIsNotOverwritten() async throws {
        let f = try fixture()
        let before = try seed(f)
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction)
        try f.transaction.validate()
        let edited = Data(#"{"hasRegisteredAccount":false}"#.utf8)
        try edited.write(to: f.live.fileURL, options: .atomic)
        try f.outcome("success")
        do {
            try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 1)
            XCTFail("User edit overwritten")
        } catch {}
        XCTAssertTrue(f.transaction.isStagingUpdate)
        XCTAssertEqual(try Data(contentsOf: f.live.fileURL), edited)
        XCTAssertEqual(try Data(contentsOf: f.transaction.backupFolder.appendingPathComponent("config.json")), before)
        XCTAssertTrue(store.hasRegisteredAccounts)
    }

    func testChangedDefaultsAndInvalidCandidateWithholdReadiness() throws {
        let f = try fixture()
        f.defaults.set(8, forKey: PreferenceKeys.refreshIntervalMinutes)
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction)
        XCTAssertNil(store.persistenceError)
        XCTAssertFalse(f.live.exists)
        try f.transaction.validate()
        f.defaults.set(12, forKey: PreferenceKeys.refreshIntervalMinutes)
        XCTAssertThrowsError(try f.transaction.validate())
        f.defaults.set(8, forKey: PreferenceKeys.refreshIntervalMinutes)
        try f.transaction.validate()
        try Data("changed".utf8).write(to: f.transaction.backupFolder.appendingPathComponent("candidate.json"))
        XCTAssertThrowsError(try f.transaction.validate())
        XCTAssertEqual(f.defaults.integer(forKey: PreferenceKeys.refreshIntervalMinutes), 8)
        XCTAssertFalse(f.live.exists)
    }

    func testEditsDuringConfirmationStayStagedAndCompletionIsRequired() async throws {
        let f = try fixture()
        let original = try seed(f)
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction)
        XCTAssertTrue(store.deferredMigration)
        XCTAssertThrowsError(try store.completeUpdateMigration())
        let commit = Task { try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 50) }
        try await Task.sleep(for: .milliseconds(30))
        store.updateRefreshInterval(minutes: 19)
        XCTAssertNil(store.persistenceError)
        XCTAssertEqual(try Data(contentsOf: f.live.fileURL), original)
        try f.outcome("success")
        try await commit.value
        try store.completeUpdateMigration()
        XCTAssertFalse(store.deferredMigration)
        XCTAssertEqual(try f.live.read()?.settings?.refreshIntervalMinutes, 19)
    }

    func testMissingHistoryAndSymlinksCannotConfirmInstallation() async throws {
        let f = try fixture()
        let fm = FileManager.default
        let missing = f.root.appendingPathComponent("missing")
        try fm.createSymbolicLink(at: f.live.fileURL, withDestinationURL: missing)
        XCTAssertThrowsError(try f.transaction.read())
        try fm.removeItem(at: f.live.fileURL)
        let original = try seed(f)
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction)
        XCTAssertTrue(store.deferredMigration)
        let pending = f.state.appendingPathComponent("pending.json")
        let request = f.root.appendingPathComponent("request")
        try fm.moveItem(at: pending, to: request)
        try fm.createSymbolicLink(at: pending, withDestinationURL: request)
        let executable = f.target.appendingPathComponent("Contents/MacOS/CodexQuotaMonitor")
        XCTAssertThrowsError(try AppUpdateState.publishReadiness(
            arguments: [executable.path, "--codex-update-nonce", f.nonce], bundle: f.target, executable: executable,
            version: "0.9.0", pid: 100, directory: f.state))
        try f.outcome("success")
        let result = f.state.appendingPathComponent("result.json")
        let other = f.root.appendingPathComponent("other")
        try fm.moveItem(at: result, to: other)
        try fm.createSymbolicLink(at: result, withDestinationURL: other)
        do {
            try await f.transaction.commitAfterInstallation(version: "0.9.0", attempts: 1)
            XCTFail("Accepted linked outcome")
        } catch {}
        let candidate = f.transaction.backupFolder.appendingPathComponent("candidate.json")
        let saved = f.root.appendingPathComponent("copy.json")
        try fm.moveItem(at: candidate, to: saved)
        try fm.createSymbolicLink(at: candidate, withDestinationURL: saved)
        XCTAssertThrowsError(try f.transaction.validate())
        try fm.removeItem(at: candidate)
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: saved)) as? [String: Any])
        XCTAssertNotNil(data.removeValue(forKey: "installation"))
        try JSONSerialization.data(withJSONObject: data).write(to: candidate)
        XCTAssertThrowsError(try f.transaction.validate())
        XCTAssertEqual(try Data(contentsOf: f.live.fileURL), original)
    }

    func testPublicationPreservesConcurrentEditsAndUnexpectedFiles() throws {
        let f = try fixture()
        let original = Data("original".utf8)
        let external = Data("user".utf8)
        let candidate = f.state.appendingPathComponent("candidate.json")
        let migration = Data("migrated".utf8)
        try migration.write(to: candidate)
        try external.write(to: f.live.fileURL)
        XCTAssertThrowsError(try UpdateSettingsTransaction.publish(
            candidate: candidate, to: f.live.fileURL, expected: external, replacement: original))
        XCTAssertEqual(try Data(contentsOf: f.live.fileURL), external)
        for prior in [original, nil] {
            XCTAssertThrowsError(try UpdateSettingsTransaction.publish(
                candidate: candidate, to: f.live.fileURL, expected: prior, replacement: migration))
            XCTAssertEqual(try Data(contentsOf: f.live.fileURL), external)
            XCTAssertEqual(try Data(contentsOf: candidate), migration)
        }
    }

    func testInvalidSettingsWithholdReadiness() throws {
        let f = try fixture()
        let original = Data("broken".utf8)
        try original.write(to: f.live.fileURL)
        let store = PreferencesStore(userDefaults: f.defaults, configurationFile: f.transaction)
        XCTAssertTrue(store.settingsLoadFailed)
        XCTAssertThrowsError(try f.transaction.validate())
        let executable = f.target.appendingPathComponent("Contents/MacOS/CodexQuotaMonitor")
        XCTAssertThrowsError(try AppUpdateState.publishReadiness(
            arguments: [executable.path, "--codex-update-nonce", f.nonce], bundle: f.target, executable: executable,
            version: "0.9.0", pid: 100, directory: f.state, settingsReady: !store.settingsLoadFailed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.state.appendingPathComponent("ready-\(f.nonce).json").path))
        XCTAssertEqual(try Data(contentsOf: f.live.fileURL), original)
    }
}
