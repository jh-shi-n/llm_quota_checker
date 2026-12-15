@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import ProviderCodex
@testable import ProviderClaude
@testable import ProviderAntigravity
@testable import QuotaFeatures
import SQLite3
import XCTest

@MainActor
final class VerifiedUsageTests: XCTestCase {
    func testAutomaticPreflightSkipPreservesPreviousManualSend() async {
        let store = UsageWindowProbeStore()
        let account = AccountSnapshot(id: "C1", email: "a@example.invalid", status: .normal)
        await store.start(for: account) { current in
            return .init(result: .init(accountID: current.id, status: .success, startedAt: Date(),
                                       completedAt: Date(), usage: .init(inputTokens: 13, outputTokens: 4)))
        }?.value
        let previous = store.presentation(for: account)
        let time = store.lastStartedAt(for: account)
        let skipped = await store.runAutomatic(for: account) { current in
            return .init(result: .init(accountID: current.id, status: .cancelled, startedAt: Date(), completedAt: Date()))
        }
        XCTAssertTrue(skipped.result.isCancelled)
        XCTAssertEqual(store.presentation(for: account), previous)
        XCTAssertEqual(store.lastStartedAt(for: account), time)
    }

    func testAutomaticReturnsResultWhenIdentityResolves() async {
        let store = UsageWindowProbeStore()
        let cached = AccountSnapshot(id: "C1", status: .loading)
        let resolved = AccountSnapshot(id: "C1", email: "a@example.invalid", planType: "plus", status: .normal)
        let result = await store.runAutomatic(for: cached) { current in
            .init(result: .init(accountID: current.id, status: .success, startedAt: Date(), completedAt: Date()),
                  refreshedAccount: resolved)
        }
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(store.presentation(for: resolved), result)
    }

    func testClaudeTailRejectsPartialOwner() throws {
        let home = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appendingPathComponent("projects/fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let url = folder.appendingPathComponent(id + ".jsonl")
        let owner = try XCTUnwrap(SessionOwner.key(user: "u", workspace: "o"))
        let first = #"{"type":"user","sessionId":"\#(id)","accountUuid":"u","organizationUuid":"o"}"#
        let partial = #"{"type":"user","sessionId":"\#(id)","accountUuid":"other"}"#
        let padding = String(repeating: "{\"type\":\"event\",\"unused\":\"012345678901234567890123456789\"}\n", count: 5000)
        let data = first + "\n" + padding
        try Data(data.utf8).write(to: url)
        XCTAssertTrue(ClaudeTranscriptMetadata.matchesOwner(home: home, sessionID: id, owner: owner))
        try Data((data + partial + "\n").utf8).write(to: url)
        XCTAssertFalse(ClaudeTranscriptMetadata.matchesOwner(home: home, sessionID: id, owner: owner))
    }

    func testProcessMatchRequiresUniqueVerifiedEndpointAndStartTime() {
        let root = SessionProcess(pid: 20, parent: 1, started: 10, executable: "/bin/codex")
        let cli = SessionProcess(pid: 21, parent: 20, started: 11, executable: "/bin/claude")
        let reused = SessionProcess(pid: 21, parent: 20, started: 20, executable: "/bin/claude")
        let targets: [String: @Sendable (String) -> Bool] = ["Claude": { $0.hasSuffix("/claude") }]
        XCTAssertTrue(root.links(thread: "parent", targets: targets, verified: [:], children: { _ in [cli] }).isEmpty)
        let verified = [cli.pid: (cli, "child", "C2", SessionActivityStatus.waiting)]
        XCTAssertTrue(root.links(thread: "parent", targets: targets, verified: verified, children: { _ in [reused] }).isEmpty)
        let links = root.links(thread: "parent", targets: targets, verified: verified, children: { _ in [cli] })
        XCTAssertEqual(links.map(\.id), ["child"])
        XCTAssertEqual(links.first?.parentThreadID, "parent")
        XCTAssertEqual(links.first?.status, .waiting)
    }

    func testRolloutOwnerIsolationAndIncrementalLines() async throws {
        let home = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date()
        let label = AccountUsageCalendar.label(now)
        func event(_ value: Int) -> String {
            #"{"timestamp":"\#(label)T00:00:00Z","type":"token_count","usage":{"input_tokens":\#(value),"output_tokens":0}}"#
        }
        func rollout(_ name: String, value: Int) throws {
            let header = #"{"type":"session_meta","payload":{"id":"\#(name)","creator_user_id":"user","creator_account_id":"\#(name)"}}"#
            try Data((header + "\n" + event(value) + "\n").utf8).write(to: dir.appendingPathComponent(name + ".jsonl"))
        }
        try rollout("A", value: 100)
        try rollout("B", value: 40)
        let owner = try XCTUnwrap(SessionOwner.key(user: "user", workspace: "B"))
        let reader = AccountRolloutReader(maxReadBytes: 17)
        let first = await reader.read(home: home, owner: owner, now: now)
        XCTAssertEqual(first.today.totalTokens, 40)
        let file = try FileHandle(forWritingTo: dir.appendingPathComponent("B.jsonl"))
        try file.seekToEnd()
        try file.write(contentsOf: Data(event(52).utf8))
        let partial = await reader.read(home: home, owner: owner, now: now)
        XCTAssertEqual(partial.today.totalTokens, 40)
        try file.write(contentsOf: Data("\n".utf8))
        try file.close()
        let second = await reader.read(home: home, owner: owner, now: now)
        XCTAssertEqual(second.today.totalTokens, 52)
        let third = await reader.read(home: home, owner: owner, now: now)
        XCTAssertEqual(third.today.totalTokens, 52)
        try rollout("B", value: 3)
        let smaller = await reader.read(home: home, owner: owner, now: now)
        XCTAssertEqual(smaller.today.totalTokens, 3)
        let switched = await reader.read(home: home, owner: SessionOwner.key(user: "user", workspace: "A")!, now: now)
        XCTAssertEqual(switched.today.totalTokens, 100)
    }

    func testWorkspaceChangeSeparatesLiveAndRestoredCache() async throws {
        let root = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = SQLiteAccountTokenUsageStore(databaseURL: root.appendingPathComponent("quota.sqlite"))
        var a = AccountSnapshot(id: "C1", email: "one@example.invalid", status: .normal)
        a.connectionID = UUID()
        a.ownerKey = SessionOwner.key(user: "user", workspace: "A")
        var b = a
        b.ownerKey = SessionOwner.key(user: "user", workspace: "B")
        XCTAssertFalse(AccountIdentityGuard.accept(b, for: a))
        let key = ["C1": a.connectionID!.uuidString]
        let tokens = AccountTokenUsageStore(repository: db)
        tokens.restore(accounts: [a], homes: ["C1": root], connectionIDs: key)
        await tokens.waitForPersistence()
        var usage = try AccountTokenUsage(result: .object(["summary": .object(["lifetimeTokens": .number(40)])]), accountEmail: a.email)
        usage.ownerKey = a.ownerKey
        tokens.loader = { _ in .success(usage) }
        await tokens.refresh(for: a)?.value
        XCTAssertEqual(tokens.snapshot(for: a)?.lifetimeTokens, 40)
        tokens.restore(accounts: [b], homes: ["C1": root], connectionIDs: key)
        XCTAssertNil(tokens.snapshot(for: b))
        let fresh = AccountTokenUsageStore(repository: db)
        fresh.restore(accounts: [b], homes: ["C1": root], connectionIDs: key)
        await fresh.waitForPersistence()
        XCTAssertNil(fresh.snapshot(for: b))
        fresh.restore(accounts: [a], homes: ["C1": root], connectionIDs: key)
        XCTAssertEqual(fresh.snapshot(for: a)?.lifetimeTokens, 40)
    }

    func testAutomaticProbeSharesManualStateAndDoesNotResend() async {
        let store = UsageWindowProbeStore()
        let account = AccountSnapshot(id: "C1", email: "a@example.invalid", status: .normal)
        var calls = 0
        let result = await store.runAutomatic(for: account) { current in
            calls += 1
            XCTAssertTrue(store.isRunning(for: account))
            XCTAssertNotNil(store.lastStartedAt(for: account))
            store.markConfirming(for: account)
            XCTAssertTrue(store.isConfirming(for: account))
            return .init(result: .init(accountID: current.id, status: .success, startedAt: Date(),
                                      completedAt: Date(), usage: .init(inputTokens: 1453, outputTokens: 4)),
                         quotaRefreshSucceeded: true, refreshedAccount: current)
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(store.presentation(for: account), result)
        XCTAssertEqual(result.result.usage?.totalTokensIncludingComponents, 1457)
        XCTAssertFalse(store.isRunning(for: account))
        store.invalidate(accountID: account.id)
        XCTAssertNil(store.presentation(for: account))
    }

    func testV1CopyPreservesOriginalAndReopensV2() throws {
        let home = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("app.sqlite")
        func sql(_ file: URL, _ query: String) throws -> Int32 {
            var handle: OpaquePointer?
            guard sqlite3_open(file.path, &handle) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_close(handle) }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, query, -1, &stmt, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
            defer { sqlite3_finalize(stmt) }
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return 0 }
            guard code == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            return sqlite3_column_int(stmt, 0)
        }
        _ = try sql(url, "CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        _ = try sql(url, "INSERT INTO meta VALUES ('schema_version','1'),('migrated','1')")
        for _ in 0..<2 {
            let db = AppDatabase(url: url)
            db.configure(slots: [])
            try db.prepare()
        }
        let version = "SELECT value FROM meta WHERE key='schema_version'"
        XCTAssertEqual(try sql(url, version), 2)
        XCTAssertEqual(try sql(url.appendingPathExtension("v1.bak"), version), 1)
    }
}
