import Foundation
import XCTest
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure
@testable import QuotaUI

@MainActor
final class AccountConnectionGuideTests: XCTestCase {
    @MainActor
    private final class Fixture {
        var events = [String]()
        var paths = [String]()
        var queryFailure: ProviderID?
        var saveFailure: ProviderID?
        var pause: ProviderID?
        var hold: CheckedContinuation<Void, Never>?
        var updates = 0
        var active = 0
        var maximumActive = 0

        func make(network: AccountSnapshotStore.NetworkState = .online,
                  start: AccountConnectionGuide.Page = .accounts,
                  environment: [String: String] = [:]) -> AccountConnectionGuide {
            let validator = AccountPathValidator(homeDirectory: URL(fileURLWithPath: "/fixture"), fileSystem: .init { _ in
                .init(exists: true, isDirectory: true, isReadable: true)
            })
            return AccountConnectionGuide(start: start, validator: validator, environment: environment, network: network,
                registeredPaths: { self.paths }, detect: { url in
                    if url.lastPathComponent == "antigravity-cli" { return [.antigravity] }
                    return ProviderRegistry.detect(url)
                }, checker: { config in await self.verify(config) },
                register: { path, provider in
                    self.events.append("register " + provider.rawValue)
                    if self.saveFailure == provider { return .failed("설정을 저장하지 못했습니다.") }
                    self.paths.append(path)
                    return .saved("C\(self.paths.count)")
                }, didRegister: { self.updates += 1 })
        }

        func verify(_ config: AccountConfig) async -> AccountSnapshot {
            active += 1
            maximumActive = max(maximumActive, active)
            defer { active -= 1 }
            events.append("check " + config.provider.rawValue)
            if pause == config.provider {
                pause = nil
                await withCheckedContinuation { hold = $0 }
            }
            if queryFailure == config.provider {
                return .init(id: config.id, status: .loginRequired, provider: config.provider)
            }
            return .init(id: config.id, remainingPercent: 38, status: .normal, provider: config.provider)
        }

        func waitUntilPaused() async throws {
            for _ in 0..<1000 {
                if hold != nil { return }
                try await Task.sleep(for: .milliseconds(1))
            }
            XCTFail("Expected a service check")
        }

        func release() {
            hold?.resume()
            hold = nil
        }
    }

    func testWelcomeAndCandidateDiscoveryNeverQueryBeforeExplicitSelection() async throws {
        let f = Fixture()
        let guide = f.make(start: .introduction, environment: ["CODEX_HOME": "~/.codex", "CLAUDE_CONFIG_DIR": "/fixture/.claude-work"])
        XCTAssertEqual(guide.page, .introduction)
        XCTAssertEqual(guide.candidates.map(\.path), ["/fixture/.codex", "/fixture/.claude", "/fixture/.claude-work",
                                                      "/fixture/.gemini/antigravity-cli"])
        XCTAssertFalse(guide.canStart)
        guide.showAccounts()
        XCTAssertNil(guide.connect())
        XCTAssertTrue(f.events.isEmpty)
        let item = try XCTUnwrap(guide.candidates.first)
        guide.changePath(item.id, to: "/fixture/.codex-work")
        guide.toggle(item.id, selected: true)
        XCTAssertTrue(guide.canStart)
        XCTAssertTrue(f.events.isEmpty)
        await guide.connect()?.value
        XCTAssertEqual(f.paths, ["/fixture/.codex-work"])
        XCTAssertEqual(guide.page, .complete)
        let snapshot = try XCTUnwrap(guide.candidates.first?.account)
        XCTAssertTrue(try XCTUnwrap(AccountSetupView.quotaSummary(snapshot)).contains("38%"))
        XCTAssertNil(guide.connect())
        XCTAssertEqual(f.updates, 1)
        guide.showAccounts()
        XCTAssertEqual(guide.page, .accounts)
        XCTAssertTrue(guide.candidates[0].locked)
    }

    func testThreeServicesVerifyAndRegisterOnceInDisplayOrder() async throws {
        let f = Fixture()
        let guide = f.make()
        for row in guide.candidates.reversed() { guide.toggle(row.id, selected: true) }
        let job = try XCTUnwrap(guide.connect())
        XCTAssertNil(guide.connect())
        await job.value
        XCTAssertEqual(f.events, ["check codex", "register codex", "check claude", "register claude",
                                  "check antigravity", "register antigravity"])
        XCTAssertEqual(f.maximumActive, 1)
        XCTAssertEqual(guide.candidates.compactMap(\.slot), ["C1", "C2", "C3"])
        XCTAssertTrue(guide.candidates.allSatisfy { $0.status == .connected && $0.locked })
        XCTAssertEqual(guide.page, .complete)
        XCTAssertEqual(f.updates, 1)
    }

    func testPartialQueryAndSaveFailureRetryOnlyFailedAccount() async throws {
        for failedWrite in [true, false] {
            let f = Fixture()
            if failedWrite { f.saveFailure = .claude } else { f.queryFailure = .claude }
            let guide = f.make()
            for row in guide.candidates { guide.toggle(row.id, selected: true) }
            await guide.connect()?.value
            XCTAssertEqual(guide.page, .accounts)
            XCTAssertEqual(guide.candidates.map(\.status), [.connected, .failed, .connected])
            XCTAssertEqual(guide.savedCount, 2)
            XCTAssertEqual(guide.failedCount, 1)
            let failed = guide.candidates[1]
            XCTAssertNil(failed.account)
            XCTAssertEqual(failed.canSaveFolder, !failedWrite)
            XCTAssertNotNil(failed.detail)
            XCTAssertEqual(f.updates, 1)
            f.queryFailure = nil
            f.saveFailure = nil
            f.events = []
            await guide.connect(only: failed.id)?.value
            XCTAssertEqual(f.events, ["check claude", "register claude"])
            XCTAssertEqual(guide.page, .complete)
            XCTAssertEqual(guide.savedCount, 3)
            XCTAssertEqual(guide.failedCount, 0)
            XCTAssertEqual(guide.results.compactMap(\.slot), ["C1", "C2", "C3"])
            XCTAssertEqual(f.updates, 2)
        }
    }

    func testCurrentLoginPickerRejectsWrongFolderAndKeepsSelectionForCorrection() async throws {
        let f = Fixture()
        let guide = f.make()
        let row = try XCTUnwrap(guide.candidates.first { $0.provider == .antigravity })
        guide.changePath(row.id, to: "/fixture/other")
        XCTAssertEqual(guide.candidates.last?.path, "/fixture/other")
        guide.toggle(row.id, selected: true)
        await guide.connect()?.value
        XCTAssertEqual(guide.candidates.last?.status, .failed)
        XCTAssertEqual(guide.candidates.last?.canSaveFolder, false)
        XCTAssertTrue(guide.candidates.last?.detail?.contains("antigravity-cli") == true)
        XCTAssertTrue(guide.shouldOnlyRetry)
        XCTAssertTrue(f.events.isEmpty)
        XCTAssertTrue(f.paths.isEmpty)
        guide.changePath(row.id, to: row.path)
        XCTAssertEqual(guide.candidates.last?.status, .ready)
        XCTAssertTrue(guide.candidates.last?.selected == true)
        XCTAssertFalse(guide.shouldOnlyRetry)
        await guide.connect()?.value
        XCTAssertEqual(guide.page, .complete)
        XCTAssertEqual(f.paths, [row.path])
        XCTAssertEqual(f.events, ["check antigravity", "register antigravity"])
    }

    func testCurrentLoginFolderAliasResolvesToTheLoginHome() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let login = dir.appendingPathComponent(".gemini/antigravity-cli")
        let link = dir.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: login, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: login)
        let f = Fixture()
        let validator = AccountPathValidator(homeDirectory: dir)
        let guide = AccountConnectionGuide(start: .accounts, validator: validator, environment: [:],
            registeredPaths: { f.paths }, detect: { url in
                url.resolvingSymlinksInPath().standardizedFileURL.path == login.resolvingSymlinksInPath().standardizedFileURL.path
                    ? [.antigravity] : []
            }, checker: { config in await f.verify(config) }, register: { path, provider in
                XCTAssertEqual(provider, .antigravity)
                f.paths.append(path)
                return .saved("C1")
            }, didRegister: {})
        let row = try XCTUnwrap(guide.candidates.first { $0.provider == .antigravity })
        guide.changePath(row.id, to: link.path)
        guide.toggle(row.id, selected: true)
        await guide.connect()?.value
        XCTAssertEqual(guide.page, .complete)
        XCTAssertEqual(f.paths, [validator.homeDirectory.appendingPathComponent(".gemini/antigravity-cli").path])
        XCTAssertEqual(f.events, ["check antigravity"])
    }

    func testOfflineEditsAreBlockedUntilStopAndQueuedWorkCannotResurrect() async throws {
        for network in [AccountSnapshotStore.NetworkState.pending, .offline] {
            for close in [true, false] {
                let f = Fixture()
                let guide = f.make(network: network)
                let row = guide.candidates[0]
                guide.toggle(row.id, selected: true)
                XCTAssertNil(guide.connect())
                XCTAssertTrue(guide.waiting)
                XCTAssertFalse(guide.isChecking)
                guide.changePath(row.id, to: "/fixture/.codex-change")
                guide.toggle(row.id, selected: false)
                guide.addFolder(for: .claude)
                guide.showIntroduction()
                XCTAssertEqual(guide.page, .accounts)
                XCTAssertEqual(guide.candidates.count, 3)
                XCTAssertEqual(guide.candidates[0].path, row.path)
                XCTAssertEqual(guide.selectedCount, 1)
                if close { guide.close() } else { guide.stop() }
                XCTAssertNil(guide.networkChanged(.online))
                XCTAssertFalse(guide.busy)
                XCTAssertTrue(f.events.isEmpty)
                XCTAssertTrue(f.paths.isEmpty)
            }
        }
    }

    func testResultOrderFollowsSavedSlotsAndPartialSuccessAllowsEntry() async throws {
        let f = Fixture()
        f.saveFailure = .claude
        let guide = f.make()
        for item in guide.candidates { guide.toggle(item.id, selected: true) }
        await guide.connect()?.value
        XCTAssertEqual(guide.connectedCount, 2)
        XCTAssertTrue(guide.shouldOnlyRetry)
        XCTAssertTrue(guide.canEnter)
        XCTAssertNil(guide.message)
        f.saveFailure = nil
        await guide.connect(only: guide.candidates[1].id)?.value
        XCTAssertEqual(guide.results.map(\.provider), [.codex, .antigravity, .claude])
        XCTAssertEqual(guide.results.map(\.slot), ["C1", "C2", "C3"])
        XCTAssertEqual(guide.connectedCount, 3)
        guide.showAccounts()
        guide.addFolder(for: .codex)
        let extra = try XCTUnwrap(guide.candidates.last)
        guide.changePath(extra.id, to: "/fixture/.codex-personal")
        guide.toggle(extra.id, selected: true)
        XCTAssertFalse(guide.canEnter)
        await guide.connect()?.value
        XCTAssertEqual(guide.remaining, 0)
        XCTAssertEqual(guide.results.count, 4)
        XCTAssertFalse(guide.canAddFolder)
    }


    func testCurrentLoginFailureNeverOffersFolderSaveOrDuplicateLogin() async throws {
        let f = Fixture()
        f.queryFailure = .antigravity
        let guide = f.make()
        let row = try XCTUnwrap(guide.candidates.first(where: { $0.provider == .antigravity }))
        guide.toggle(row.id, selected: true)
        await guide.connect()?.value
        XCTAssertEqual(guide.candidates.last?.status, .failed)
        XCTAssertEqual(guide.candidates.last?.canSaveFolder, false)
        guide.saveFolder(row.id)
        XCTAssertTrue(f.paths.isEmpty)
        f.queryFailure = nil
        await guide.connect(only: row.id)?.value
        XCTAssertEqual(f.paths, [row.path])
        XCTAssertEqual(f.make().candidates.last?.status, .existing)
    }

    func testFailedFolderCanBeSavedExplicitlyWithoutShowingAConnectedAccount() async {
        let f = Fixture()
        f.queryFailure = .codex
        let guide = f.make()
        let row = guide.candidates[0]
        guide.toggle(row.id, selected: true)
        await guide.connect()?.value
        XCTAssertTrue(f.paths.isEmpty)
        XCTAssertEqual(guide.page, .accounts)
        guide.saveFolder(row.id)
        XCTAssertEqual(guide.candidates[0].status, .savedFolder)
        XCTAssertNil(guide.candidates[0].account)
        XCTAssertEqual(f.paths, [row.path])
        XCTAssertEqual(guide.page, .complete)
    }

    func testPendingOfflineAndRecoveryOnlyRunCurrentSelection() async {
        let f = Fixture()
        let guide = f.make(network: .pending)
        guide.toggle(guide.candidates[0].id, selected: true)
        XCTAssertNil(guide.connect())
        XCTAssertTrue(guide.waiting)
        XCTAssertFalse(guide.message?.contains("오프라인") == true)
        XCTAssertNil(guide.networkChanged(.offline))
        XCTAssertTrue(guide.message?.contains("오프라인") == true)
        XCTAssertTrue(f.events.isEmpty)
        await guide.networkChanged(.online)?.value
        XCTAssertEqual(f.events, ["check codex", "register codex"])
        XCTAssertNil(guide.networkChanged(.online))
    }

    func testStopOrEditWhileWaitingDoesNotResurrectQueuedChecks() async {
        for close in [false, true] {
            let f = Fixture()
            let guide = f.make(network: .pending)
            let row = guide.candidates[0]
            guide.toggle(row.id, selected: true)
            XCTAssertNil(guide.connect())
            let queued = guide.networkChanged(.online)
            guide.changePath(row.id, to: "/fixture/.codex-work")
            guide.addFolder(for: .codex)
            guide.toggle(row.id, selected: false)
            XCTAssertEqual(guide.candidates.count, 3)
            XCTAssertEqual(guide.candidates[0].path, row.path)
            XCTAssertTrue(guide.candidates[0].selected)
            if close {
                guide.close()
            } else {
                guide.stop()
                guide.changePath(row.id, to: "/fixture/.codex-work")
                XCTAssertEqual(guide.candidates[0].path, "/fixture/.codex-work")
            }
            await queued?.value
            XCTAssertFalse(guide.waiting)
            XCTAssertTrue(f.events.isEmpty)
            XCTAssertTrue(f.paths.isEmpty)
        }
    }

    func testClosingOrLosingNetworkDuringSecondCheckKeepsFirstSlot() async throws {
        for close in [true, false] {
            let f = Fixture()
            f.pause = .claude
            let guide = f.make()
            for row in guide.candidates { guide.toggle(row.id, selected: true) }
            let task = try XCTUnwrap(guide.connect())
            try await f.waitUntilPaused()
            if close { guide.close() } else { _ = guide.networkChanged(.offline) }
            XCTAssertEqual(f.updates, 1)
            f.release()
            await task.value
            XCTAssertEqual(f.paths, ["/fixture/.codex"])
            await guide.networkChanged(.online)?.value
            XCTAssertEqual(f.paths.count, close ? 1 : 3)
            XCTAssertEqual(f.events.filter { $0 == "check codex" }.count, 1)
            XCTAssertEqual(f.events.filter { $0 == "register claude" }.count, close ? 0 : 1)
        }
    }

    func testAllFailedSelectionsRemainIndividuallyRetryable() async throws {
        let f = Fixture()
        let guide = f.make()
        let rows = Array(guide.candidates.prefix(2))
        for row in rows { guide.toggle(row.id, selected: true) }
        f.queryFailure = .codex
        f.saveFailure = .claude
        await guide.connect()?.value
        XCTAssertTrue(guide.shouldOnlyRetry)
        XCTAssertFalse(guide.canEnter)
        XCTAssertTrue(guide.candidates.prefix(2).allSatisfy { $0.status == .failed && $0.detail != nil })
        f.queryFailure = nil
        f.saveFailure = nil
        f.events.removeAll()
        await guide.connect(only: rows[1].id)?.value
        XCTAssertEqual(f.events, ["check claude", "register claude"])
        XCTAssertTrue(guide.canEnter)
        XCTAssertTrue(guide.shouldOnlyRetry)
        await guide.connect(only: rows[0].id)?.value
        XCTAssertEqual(guide.page, .complete)
        XCTAssertEqual(guide.results.map(\.provider), [.claude, .codex])
    }

    func testUnreadableCurrentLoginPreservesFolderError() async {
        let model = AccountSetupModel(validator: AccountPathValidator(homeDirectory: URL(fileURLWithPath: "/fixture"),
            fileSystem: .init { _ in .init(exists: true, isDirectory: true, isReadable: false) }))
        model.path = "/fixture/.gemini/antigravity-cli"
        model.selectedProvider = .antigravity
        await model.checkConnection()
        XCTAssertEqual(model.message, AccountPathValidation.unreadable.userMessage)
        XCTAssertFalse(model.canFinish)
    }

    func testMissingLoginFolderUsesCLIInstructionsWithoutQuery() async {
        let model = AccountSetupModel(validator: AccountPathValidator(homeDirectory: URL(fileURLWithPath: "/fixture"),
            fileSystem: .init { _ in .init(exists: false, isDirectory: false, isReadable: false) }),
            checker: { config in
                XCTFail("Must not run a CLI for a missing folder")
                return .notConfigured(id: config.id)
            })
        model.path = "/fixture/.gemini/antigravity-cli"
        model.selectedProvider = .antigravity
        await model.checkConnection()
        XCTAssertTrue(model.message?.contains("agy login") == true)
        XCTAssertFalse(model.canFinish)
    }

    func testMissingCurrentLoginPromptsForLoginRatherThanAFolder() async throws {
        let model = AccountSetupModel(validator: AccountPathValidator(homeDirectory: URL(fileURLWithPath: "/fixture"),
            fileSystem: .init { _ in .init(exists: true, isDirectory: true, isReadable: true) }))
        model.detect = { _ in [] }
        model.path = "/fixture/.gemini/antigravity-cli"
        model.selectedProvider = .antigravity
        await model.checkConnection()
        XCTAssertTrue(model.message?.contains("agy login") == true)
        XCTAssertFalse(model.canFinish)
    }

    func testDirectCancellationStopsTheUnderlyingCheck() async throws {
        let began = expectation(description: "check started")
        let cancelled = expectation(description: "check cancelled")
        let guide = AccountConnectionGuide(start: .accounts, validator: AccountPathValidator(
            homeDirectory: URL(fileURLWithPath: "/fixture"), fileSystem: .init { _ in
                .init(exists: true, isDirectory: true, isReadable: true)
            }), environment: [:], registeredPaths: { [] }, checker: { config in
                began.fulfill()
                do { try await Task.sleep(for: .seconds(3)) } catch { cancelled.fulfill() }
                return .init(id: config.id, status: .normal)
            }, register: { _, _ in XCTFail("Saved after cancellation"); return .failed("cancelled") }, didRegister: {})
        guide.toggle(guide.candidates[0].id, selected: true)
        let task = try XCTUnwrap(guide.connect())
        await fulfillment(of: [began], timeout: 1)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 1)
        await task.value
        XCTAssertFalse(guide.busy)
        XCTAssertEqual(guide.savedCount, 0)
    }

    func testFastReconnectWaitsForTheCancelledRequestBeforeRetrying() async throws {
        let f = Fixture()
        f.pause = .codex
        let guide = f.make()
        guide.toggle(guide.candidates[0].id, selected: true)
        let first = try XCTUnwrap(guide.connect())
        try await f.waitUntilPaused()
        XCTAssertNil(guide.networkChanged(.offline))
        let next = try XCTUnwrap(guide.networkChanged(.online))
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(f.events, ["check codex"])
        f.release()
        await first.value
        await next.value
        XCTAssertEqual(f.maximumActive, 1)
        XCTAssertEqual(f.events, ["check codex", "check codex", "register codex"])
    }

    func testReplacedCandidateCannotSaveAnotherHomeAndRealSlotsSurviveRestart() async throws {
        let suite = "GuideAccounts." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: home)
        }
        let folder = home.appendingPathComponent(".codex")
        let work = home.appendingPathComponent(".codex-work")
        let claude = home.appendingPathComponent(".claude")
        for url in [work, claude] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        try fm.createSymbolicLink(at: folder, withDestinationURL: work)
        let config = AppConfigurationFile(fileURL: home.appendingPathComponent("config.json"))
        let preferences = PreferencesStore(userDefaults: defaults, configurationFile: config)
        let f = Fixture()
        f.pause = .codex
        let guide = AccountConnectionGuide(start: .accounts, validator: AccountPathValidator(homeDirectory: home),
            environment: ["CODEX_HOME": work.path], registeredPaths: { preferences.accountPaths },
            checker: { await f.verify($0) }, register: { path, provider in
                guard let id = preferences.registerAccount(path: path, provider: provider) else { return .failed("write failed") }
                return .saved(id)
            }, didRegister: {})
        XCTAssertEqual(guide.candidates.filter { $0.provider == .codex }.count, 1)
        let first = guide.candidates[0]
        guide.toggle(first.id, selected: true)
        let attempt = try XCTUnwrap(guide.connect())
        try await f.waitUntilPaused()
        try fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        f.release()
        await attempt.value
        XCTAssertFalse(preferences.hasRegisteredAccounts)
        XCTAssertEqual(guide.candidates[0].status, .failed)
        guide.toggle(guide.candidates[1].id, selected: true)
        await guide.connect()?.value
        let restored = PreferencesStore(userDefaults: defaults, configurationFile: config)
        XCTAssertEqual(restored.slots.compactMap { $0.connection?.provider }, [.codex, .claude])
        XCTAssertEqual(restored.connectionIDs, preferences.connectionIDs)
        XCTAssertFalse(restored.requiresAccountSetup)
    }

    func testDuplicateAndFullSlotsRejectNewChecksWithoutChangingExistingAccounts() async {
        let f = Fixture()
        let guide = f.make()
        let row = guide.candidates[0]
        guide.addFolder(for: .codex)
        let extra = guide.candidates.last!
        guide.changePath(extra.id, to: row.path)
        guide.toggle(row.id, selected: true)
        guide.toggle(extra.id, selected: true)
        XCTAssertNil(guide.connect())
        XCTAssertNotNil(guide.message)
        XCTAssertTrue(f.events.isEmpty)
        guide.changePath(extra.id, to: "/fixture/.codex-other")
        f.paths = ["/a", "/b", "/c"]
        XCTAssertNil(guide.connect())
        XCTAssertTrue(guide.message?.contains("슬롯") == true)
        f.paths = ["/a", "/b", "/c", "/d"]
        let full = f.make()
        full.toggle(full.candidates[0].id, selected: true)
        XCTAssertEqual(full.selectedCount, 0)
        XCTAssertNil(full.connect())
        XCTAssertTrue(f.events.isEmpty)
        XCTAssertEqual(f.paths, ["/a", "/b", "/c", "/d"])
    }
}
