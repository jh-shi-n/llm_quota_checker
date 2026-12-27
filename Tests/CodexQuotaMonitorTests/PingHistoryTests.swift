import Foundation
import SQLite3
import XCTest
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure
@testable import QuotaUI

@MainActor
final class PingHistoryTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_800_000_000)
    private let slots = [ProviderID.codex, .claude, .antigravity].enumerated().map { index, provider in
        Slot(index: index + 1, connection: Connection(folderPath: "/private/hidden-\(index)", provider: provider))
    }

    private func account(_ index: Int) -> AccountSnapshot {
        let connection = slots[index].connection!
        var value = AccountSnapshot(id: "C\(index + 1)", email: "hidden-\(index)@example.invalid", planType: "private-plan",
            primaryUsedPercent: 80, secondaryUsedPercent: 20, primaryResetAt: time.addingTimeInterval(-1),
            secondaryResetAt: time.addingTimeInterval(604800), lastUpdated: time.addingTimeInterval(-5),
            status: .normal, provider: connection.provider)
        value.connectionID = connection.id
        if index == 1 { value.verifiedLoginID = "private-organization" }
        value.primaryResetObservation = .stableObserved
        value.secondaryResetObservation = .stableObserved
        return value
    }

    private func sent(_ account: AccountSnapshot, offset: Int, tokens: Int? = nil, failed: Bool = false) -> UsageWindowProbePresentationResult {
        let when = time.addingTimeInterval(Double(offset))
        let model = ["C1": "gpt-6-luna", "C2": "haiku", "C3": "gemini-4-flash"][account.id]!
        let result = UsageWindowProbeResult(accountID: account.id, status: failed ? .failure : .success,
            startedAt: when.addingTimeInterval(-2), completedAt: when.addingTimeInterval(1),
            usage: tokens.map { .init(totalTokens: $0) }, failureCategory: failed ? .timeout : nil,
            userMessage: "private-cli-output", commandMetadata: .init(modelIdentifier: model), executedAt: when)
        return .init(result: result, quotaRefreshSucceeded: failed ? nil : true, refreshedAccount: failed ? nil : account,
            resetConfirmation: failed ? nil : .init(primary: .stableObserved, secondary: .stableObserved, account: account,
                lastRefreshSucceeded: true, isCurrentAccount: true, queryCount: 1))
    }

    private func database(_ url: URL) -> SQLitePingHistoryStore {
        let db = AppDatabase(url: url)
        db.configure(slots: slots)
        return SQLitePingHistoryStore(database: db)
    }

    private func store(_ url: URL, openDetails: Bool = true) async -> UsageWindowProbeStore {
        let result = UsageWindowProbeStore(repository: database(url))
        result.configure(slots: slots)
        await result.waitForPersistence()
        if openDetails {
            for index in slots.indices { await result.loadHistory(for: account(index)) }
        }
        return result
    }

    private func fixture() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("app.sqlite")
    }

    func testLatestManualAndAutomaticPerProviderSurvivesRestartWithoutRestoringQuota() async throws {
        let url = fixture()
        let live = await store(url)
        for index in slots.indices {
            let state = account(index)
            XCTAssertNil(live.presentation(for: state))
            let first = sent(state, offset: 0, tokens: 90)
            let second = sent(state, offset: 10 + index, tokens: 15 + index)
            await live.start(for: state) { _ in first }?.value
            let returned = await live.runAutomatic(for: state) { _ in second }
            XCTAssertEqual(returned, second)
            XCTAssertEqual(live.presentation(for: state), second)
        }
        await live.waitForPersistence()
        let restored = await store(url)
        for index in slots.indices {
            var state = account(index)
            state.configurationGeneration += 1
            let value = try XCTUnwrap(restored.presentation(for: state))
            let when = time.addingTimeInterval(Double(10 + index))
            XCTAssertNil(value.refreshedAccount)
            XCTAssertNil(value.resetConfirmation?.account)
            XCTAssertEqual(restored.lastStartedAt(for: state), when)
            XCTAssertEqual(value.result.commandMetadata.modelIdentifier, sent(state, offset: 0).result.commandMetadata.modelIdentifier)
            let section = UsageWindowProbeSection(account: state, probe: value)
            XCTAssertEqual(section.lastRunText, AccountDashboardFormatting.dateText(when, timeStyle: .medium))
            XCTAssertEqual(section.tokenText, "\(15 + index) 토큰")
            XCTAssertEqual(section.resultText, "전송 완료 · 5시간 할당량 시간 고정 · 주간 할당량 시간 고정")
            let last = sent(state, offset: 60 + index)
            await restored.start(for: state) { _ in last }?.value
        }
        await restored.waitForPersistence()
        let again = await store(url)
        for index in slots.indices {
            let state = account(index)
            let value = try XCTUnwrap(again.presentation(for: state))
            XCTAssertEqual(again.lastStartedAt(for: state), time.addingTimeInterval(Double(60 + index)))
            XCTAssertEqual(UsageWindowProbeSection(account: state, probe: value).tokenText, "—")
        }
        for slot in slots {
            XCTAssertNotNil(try database(url).latest(for: XCTUnwrap(slot.connection?.id)))
        }
        let bytes = try Data(contentsOf: url)
        for secret in ["private-cli-output", "hidden-", "example.invalid", "private-plan", "private-organization", "folderPath"] {
            XCTAssertNil(bytes.range(of: Data(secret.utf8)))
        }
    }

    func testDelayedInitialSummaryCannotUndoConfirmationForTheSameExecution() async throws {
        let url = fixture()
        let live = await store(url)
        var state = account(0)
        let confirmed = sent(state, offset: 0)
        await live.start(for: state) { _ in confirmed }?.value
        await live.waitForPersistence()
        // Simulate a SELECT returning the pre-confirmation snapshot after the final write.
        let early = try XCTUnwrap(StoredPing(account: state, result: confirmed.result,
            refreshed: nil, primary: nil, secondary: nil))
        try database(url).save(early, for: XCTUnwrap(state.connectionID))
        state.configurationGeneration += 1
        await live.loadHistory(for: state)
        XCTAssertEqual(live.presentation(for: state)?.resetConfirmation?.primary, .stableObserved)
    }

    func testWallClockChangeDuringPingKeepsBothActualDates() async throws {
        let url = fixture()
        let state = account(0)
        let end = time.addingTimeInterval(-10)
        let value = UsageWindowProbeResult(accountID: state.id, status: .failure, startedAt: time,
            completedAt: end, failureCategory: .timeout, executedAt: time)
        let live = await store(url)
        await live.start(for: state) { _ in .init(result: value) }?.value
        await live.waitForPersistence()
        let reopened = await store(url)
        XCTAssertEqual(reopened.lastStartedAt(for: state), time)
        XCTAssertEqual(reopened.presentation(for: state)?.result.completedAt, end)
    }

    func testNoHistoryIsInferredFromQuotaOrAnUnverifiedResult() async throws {
        let url = fixture()
        let live = await store(url)
        let state = account(1)
        let time = self.time
        await live.start(for: state) { active in
            .init(result: .init(accountID: active.id, status: .success, startedAt: time, completedAt: time,
                                usage: .init(totalTokens: 23)), refreshedAccount: active)
        }?.value
        XCTAssertNil(live.presentation(for: state))
        XCTAssertNotNil(live.notice(for: state))
        let rejected = AccountDashboardDefaults.unavailableProbe(accountID: state.id, category: .authenticationFailure)
        await live.start(for: state) { _ in rejected }?.value
        await live.waitForPersistence()
        XCTAssertNil(live.presentation(for: state))
        XCTAssertEqual(live.notice(for: state), "실행 전 오류 · 로그인 확인 실패")
        let copy = await store(url)
        XCTAssertNil(copy.presentation(for: state))
        let section = UsageWindowProbeSection(account: state, probe: copy.presentation(for: state))
        XCTAssertEqual(section.resultText, "기록 없음")
        XCTAssertEqual(section.lastRunText, "—")
        XCTAssertEqual(section.tokenText, "—")
    }

    func testFailureReasonsAreIdenticalBeforeAndAfterRelaunchForEveryProvider() async throws {
        let url = fixture()
        var current = await store(url)
        let reasons: [(UsageWindowProbeFailureCategory, String)] = [
            (.emptyResponse, "응답 없음"), (.commandFailure, "전송 실패"), (.timeout, "응답 시간 초과"),
            (.malformedOutput, "응답 형식 오류"), (.authenticationFailure, "로그인 확인 실패")
        ]
        for (offset, item) in reasons.enumerated() {
            let launch = time.addingTimeInterval(Double(offset))
            for index in slots.indices {
                let state = account(index)
                let failure = UsageWindowProbeResult(accountID: state.id, status: .failure,
                    startedAt: launch, completedAt: launch, failureCategory: item.0,
                    userMessage: "PRIVATE_OUTPUT", executedAt: launch)
                _ = await current.runAutomatic(for: state) { _ in .init(result: failure) }
            }
            await current.waitForPersistence()
            let restored = await store(url)
            for index in slots.indices {
                let state = account(index)
                for source in [current, restored] {
                    let section = UsageWindowProbeSection(account: state, probe: source.presentation(for: state))
                    XCTAssertEqual(section.resultText, "오류 · " + item.1)
                    XCTAssertEqual(section.tokenText, "—")
                    XCTAssertEqual(source.lastStartedAt(for: state), launch)
                }
            }
            current = restored
        }
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("PRIVATE_OUTPUT".utf8)))
    }

    func testSkippedPreflightAndOutOfOrderResultsDoNotOverwriteLatestExecution() async throws {
        let url = fixture()
        let state = account(2)
        let live = await store(url)
        let accepted = sent(state, offset: 30, tokens: 91)
        await live.start(for: state) { _ in accepted }?.value
        let rejected = AccountDashboardDefaults.unavailableProbe(accountID: state.id, category: .rateLimited)
        _ = await live.runAutomatic(for: state) { _ in rejected }
        await live.start(for: state) { _ in rejected }?.value
        XCTAssertNotNil(live.notice(for: state))
        let old = sent(state, offset: 10, tokens: 9)
        _ = await live.runAutomatic(for: state) { _ in old }
        XCTAssertEqual(live.presentation(for: state), accepted)
        let cancelled = UsageWindowProbePresentationResult(result: .init(accountID: state.id, status: .cancelled,
            startedAt: time, completedAt: time))
        _ = await live.runAutomatic(for: state) { _ in cancelled }
        await live.waitForPersistence()
        let copy = await store(url)
        XCTAssertEqual(copy.lastStartedAt(for: state), accepted.result.executedAt)
        _ = await copy.runAutomatic(for: state) { _ in old }
        XCTAssertEqual(copy.lastStartedAt(for: state), accepted.result.executedAt)
        let failed = sent(state, offset: 50, failed: true)
        _ = await copy.runAutomatic(for: state) { _ in failed }
        await copy.waitForPersistence()
        let reopened = await store(url)
        XCTAssertEqual(reopened.lastStartedAt(for: state), failed.result.executedAt)
        XCTAssertEqual(reopened.presentation(for: state)?.failureCategory, .timeout)
        XCTAssertNil(reopened.presentation(for: state)?.usage)
    }

    func testHistoryFollowsOnlyTheVerifiedConnectionAndPrunesOnRemoval() async throws {
        let url = fixture()
        let live = await store(url)
        let state = account(1)
        let result = sent(state, offset: 0)
        await live.start(for: state) { _ in result }?.value
        await live.waitForPersistence()
        let restored = await store(url)
        for key in ["email", "plan", "organization", "provider", "connection", "missing"] {
            var changed = state
            switch key {
            case "email": changed.email = "changed@example.invalid"
            case "plan": changed.planType = "other"
            case "organization": changed.verifiedLoginID = "new"
            case "provider": changed.provider = .antigravity
            case "connection": changed.connectionID = UUID()
            default: changed.email = nil
            }
            for source in [live, restored] {
                XCTAssertNil(source.presentation(for: changed), key)
                XCTAssertNil(source.lastStartedAt(for: changed), key)
            }
        }
        var moved = state
        moved.id = "C4"
        XCTAssertEqual(restored.presentation(for: moved)?.result.accountID, "C4")
        restored.configure(slots: [slots[0], slots[2]])
        await restored.waitForPersistence()
        XCTAssertNil(restored.presentation(for: state))
        live.configure(slots: [])
        await live.waitForPersistence()
        XCTAssertNil(live.presentation(for: state))
        XCTAssertNil(live.notice(for: state))
        let copy = await store(url)
        XCTAssertNil(copy.presentation(for: state))
    }

    func testAutomaticResetAndManualRunShareOneGateAndAnInterruptedConfirmationPersists() async throws {
        let url = fixture()
        let live = await store(url)
        let before = account(0)
        var reset = before
        reset.primaryUsedPercent = 0
        reset.primaryResetAt = time.addingTimeInterval(18000)
        reset.primaryResetObservation = .checking
        reset.lastUpdated = time
        let sent = sent(reset, offset: 4, tokens: 32)
        let clock = time
        var count = 0
        let coordinator = AutomaticResetPingCoordinator(refresh: { _ in reset }, probe: { state in
            await live.runAutomatic(for: state) { current in
                count += 1
                XCTAssertTrue(live.isRunning(for: current))
                XCTAssertNil(live.start(for: current) { _ in XCTFail("Duplicate manual Ping"); return sent })
                live.markConfirming(for: current, sent: sent.result)
                XCTAssertTrue(live.isConfirming(for: current))
                return sent
            }
        }, notify: { _ in XCTFail("Unexpected failure") }, now: { clock }, sleep: { _ in })
        coordinator.reconcile(states: [before], pingProviders: [.codex])
        coordinator.reconcile(states: [reset], pingProviders: [.codex])
        await coordinator.waitForPendingOperations()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(live.presentation(for: reset), sent)
        let fresh = self.sent(reset, offset: 30, tokens: 81)
        let task = try XCTUnwrap(live.start(for: reset) { state in
            let collision = await live.runAutomatic(for: state) { _ in XCTFail("Duplicate automatic Ping"); return sent }
            XCTAssertEqual(collision.failureCategory, .alreadyRunning)
            live.markConfirming(for: state, sent: fresh.result)
            live.cancelAll()
            return sent
        })
        await task.value
        await live.waitForPersistence()
        let copy = await store(url)
        let latest = try XCTUnwrap(copy.presentation(for: reset))
        XCTAssertEqual(latest.result.executedAt, fresh.result.executedAt)
        XCTAssertEqual(latest.usage?.totalTokens, 81)
        XCTAssertNil(latest.resetConfirmation)
        XCTAssertFalse(copy.isRunning(for: reset))
    }

    func testCancellationPropagatesFromAutomaticCoordinatorWithoutAFalseSend() async throws {
        let live = UsageWindowProbeStore()
        let state = account(2)
        let before = sent(state, offset: 0)
        await live.start(for: state) { _ in before }?.value
        let queued = expectation(description: "Automatic preflight")
        let task = Task {
            await live.runAutomatic(for: state) { _ in
                queued.fulfill()
                do { try await Task.sleep(for: .seconds(3)); XCTFail("Expected cancellation") } catch {}
                return .init(result: .init(accountID: state.id, status: .cancelled, startedAt: Date(), completedAt: Date()))
            }
        }
        await fulfillment(of: [queued], timeout: 2)
        task.cancel()
        let returned = await task.value
        XCTAssertTrue(returned.result.isCancelled)
        XCTAssertEqual(live.presentation(for: state), before)
        XCTAssertFalse(live.isRunning(for: state))
    }

    func testOnlyAnActualLaunchCanReplaceHistoryWhenAnAutomaticPingIsCancelled() async throws {
        let url = fixture()
        let live = await store(url)
        let state = account(1)
        let before = sent(state, offset: 0, tokens: 12)
        await live.start(for: state) { _ in before }?.value
        let launched = time.addingTimeInterval(9)
        let ready = expectation(description: "CLI started")
        let task = Task {
            await live.runAutomatic(for: state) { _ in
                ready.fulfill()
                do { try await Task.sleep(for: .seconds(3)); XCTFail("Expected cancellation") } catch {}
                return .init(result: .init(accountID: state.id, status: .cancelled, startedAt: launched,
                    completedAt: launched.addingTimeInterval(1), executedAt: launched))
            }
        }
        await fulfillment(of: [ready], timeout: 2)
        task.cancel()
        _ = await task.value
        await live.waitForPersistence()
        let copy = await store(url)
        let latest = try XCTUnwrap(copy.presentation(for: state))
        XCTAssertEqual(copy.lastStartedAt(for: state), launched)
        let section = UsageWindowProbeSection(account: state, probe: latest)
        XCTAssertEqual(section.resultText, "취소됨")
        XCTAssertEqual(section.tokenText, "—")
    }

    func testSQLiteKeepsNewerExecutionsWhenAStaleStoreWritesAndRejectsLinkedDatabase() async throws {
        let url = fixture()
        let first = await store(url)
        let stale = await store(url)
        let account = account(0)
        let newer = sent(account, offset: 30, tokens: 55)
        let older = sent(account, offset: 0, tokens: 1)
        await first.start(for: account) { _ in newer }?.value
        await first.waitForPersistence()
        _ = await stale.runAutomatic(for: account) { _ in older }
        await stale.waitForPersistence()
        let copy = await store(url)
        XCTAssertEqual(copy.lastStartedAt(for: account), newer.result.executedAt)
        XCTAssertEqual(copy.presentation(for: account)?.usage?.totalTokens, 55)
        let link = url.deletingLastPathComponent().appendingPathComponent("linked.sqlite")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let id = try XCTUnwrap(account.connectionID)
        XCTAssertThrowsError(try database(link).latest(for: id))
        XCTAssertNotNil(try database(url).latest(for: id))
    }

    func testCompletedSendSurvivesCancellationJustBeforeConfirmation() async throws {
        let url = fixture()
        let live = await store(url)
        let state = account(2)
        let sent = sent(state, offset: 10, tokens: 38)
        _ = await live.runAutomatic(for: state) { active in
            withUnsafeCurrentTask { $0?.cancel() }
            live.markConfirming(for: active, sent: sent.result)
            XCTAssertFalse(live.isConfirming(for: active))
            return .init(result: sent.result, isCurrentAccount: false)
        }
        await live.waitForPersistence()
        let restored = await store(url)
        XCTAssertEqual(restored.lastStartedAt(for: state), sent.result.executedAt)
        XCTAssertEqual(restored.presentation(for: state)?.usage?.totalTokens, 38)
        XCTAssertNil(restored.presentation(for: state)?.resetConfirmation)
        let next = self.sent(state, offset: 20, tokens: 5)
        _ = await restored.runAutomatic(for: state) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return next
        }
        await restored.waitForPersistence()
        let final = await store(url)
        XCTAssertEqual(final.lastStartedAt(for: state), next.result.executedAt)
        XCTAssertEqual(final.presentation(for: state)?.usage?.totalTokens, 5)
    }

    func testUnconfiguredAndCancelledStartsAreNotCollisionsAndCannotOverwriteHistory() async throws {
        let url = fixture()
        let empty = AppDatabase(url: url)
        empty.configure(slots: [])
        try SQLitePingHistoryStore(database: empty).prune(keeping: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let live = await store(url)
        let state = account(2)
        let runner: UsageWindowProbeRunner = { current in
            XCTFail("Unexpected CLI execution")
            return AccountDashboardDefaults.unavailableProbe(accountID: current.id)
        }
        var offline = state
        offline.status = .offline
        let skipped = await live.runAutomatic(for: offline, runner: runner)
        XCTAssertTrue(skipped.result.isCancelled)
        XCTAssertNil(skipped.failureCategory)
        let missing = await live.runAutomatic(for: .notConfigured(id: state.id), runner: runner)
        XCTAssertEqual(missing.failureCategory, .notConfigured)
        XCTAssertNil(missing.result.executedAt)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await live.runAutomatic(for: state, runner: runner)
        }
        let stopped = await task.value
        XCTAssertTrue(stopped.result.isCancelled)
        XCTAssertNil(stopped.failureCategory)
        XCTAssertNil(live.lastStartedAt(for: state))
    }

    func testMissingModelRemainsAbsentWithoutLosingTheExecutionTime() async throws {
        let url = fixture()
        let live = await store(url)
        let state = account(2)
        let value = UsageWindowProbeResult(accountID: state.id, status: .success, startedAt: time, completedAt: time,
            commandMetadata: .init(modelIdentifier: ""), executedAt: time)
        await live.start(for: state) { _ in .init(result: value) }?.value
        await live.waitForPersistence()
        let restored = await store(url)
        let latest = try XCTUnwrap(restored.presentation(for: state))
        XCTAssertEqual(latest.result.executedAt, time)
        XCTAssertTrue(latest.result.commandMetadata.modelIdentifier.isEmpty)
    }

    func testOnlyOpeningTheAffectedAccountRetriesItsOwnStoredRow() async throws {
        let url = fixture()
        let live = await store(url)
        let first = account(0), second = account(1), empty = account(2)
        let saved = sent(second, offset: 5, tokens: 37)
        await live.start(for: second) { _ in saved }?.value
        await live.waitForPersistence()
        let blocked = await store(url, openDetails: false)
        XCTAssertNil(blocked.presentation(for: second))

        var lock: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &lock), SQLITE_OK)
        defer { sqlite3_close(lock) }
        XCTAssertEqual(sqlite3_exec(lock, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        await blocked.loadHistory(for: second)
        XCTAssertNotNil(blocked.notice(for: second))
        XCTAssertNil(blocked.notice(for: first))
        XCTAssertNil(blocked.presentation(for: second))
        XCTAssertEqual(sqlite3_exec(lock, "ROLLBACK", nil, nil, nil), SQLITE_OK)

        let next = sent(first, offset: 30)
        await blocked.start(for: first) { _ in next }?.value
        await blocked.waitForPersistence()
        await blocked.loadHistory(for: first)
        XCTAssertEqual(blocked.lastStartedAt(for: first), next.result.executedAt)
        XCTAssertNil(blocked.presentation(for: second))
        XCTAssertNotNil(blocked.notice(for: second))

        await blocked.loadHistory(for: empty)
        let section = UsageWindowProbeSection(account: empty, probe: blocked.presentation(for: empty))
        XCTAssertEqual(section.lastRunText, "—")
        XCTAssertEqual(section.resultText, "기록 없음")
        XCTAssertEqual(section.tokenText, "—")
        XCTAssertNil(blocked.presentation(for: second))
        await blocked.loadHistory(for: second)
        XCTAssertNil(blocked.notice(for: second))
        XCTAssertEqual(blocked.presentation(for: second)?.usage?.totalTokens, 37)
        XCTAssertEqual(blocked.lastStartedAt(for: second), saved.result.executedAt)
        XCTAssertNil(blocked.presentation(for: empty))
    }

    func testBadRowDoesNotHideOtherAccountsAndWriteFailuresKeepCurrentPresentation() async throws {
        let url = fixture()
        let live = await store(url)
        let first = account(0), second = account(1)
        for state in [first, second] {
            let result = sent(state, offset: 0)
            await live.start(for: state) { _ in result }?.value
        }
        await live.waitForPersistence()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let id = try XCTUnwrap(first.connectionID).uuidString
        XCTAssertEqual(sqlite3_exec(db, "UPDATE ping_history SET snapshot=x'00' WHERE connection_id='\(id)'", nil, nil, nil), SQLITE_OK)
        let copy = await store(url)
        XCTAssertNil(copy.presentation(for: first))
        XCTAssertNotNil(copy.presentation(for: second))
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_ping BEFORE INSERT ON ping_history BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        let updated = sent(first, offset: 30)
        _ = await copy.runAutomatic(for: first) { _ in updated }
        await copy.waitForPersistence()
        XCTAssertNotNil(copy.notice(for: first))
        XCTAssertEqual(copy.presentation(for: first), updated)
        XCTAssertNil(copy.notice(for: second))
        XCTAssertEqual(sqlite3_exec(db, "DROP TRIGGER fail_ping", nil, nil, nil), SQLITE_OK)
        let next = sent(first, offset: 40)
        await copy.start(for: first) { _ in next }?.value
        await copy.waitForPersistence()
        XCTAssertNil(copy.notice(for: first))
        let final = await store(url)
        XCTAssertEqual(final.lastStartedAt(for: first), next.result.executedAt)
        XCTAssertNotNil(final.presentation(for: second))
    }
}
