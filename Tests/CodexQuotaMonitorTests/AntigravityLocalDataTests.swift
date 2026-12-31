import Foundation
import SQLite3
import XCTest
@testable import ProviderAntigravity
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure

@MainActor
final class AntigravityLocalDataTests: XCTestCase {
    private let email = "tester@example.invalid"
    private let now = ISO8601DateFormatter().date(from: "2026-01-10T00:01:00Z")!

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @discardableResult
    private func write(_ text: String, home: URL, session: String = UUID().uuidString, full: Bool = true) throws -> URL {
        let logs = home.appendingPathComponent("brain/\(session)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let url = logs.appendingPathComponent(full ? "transcript_full.jsonl" : "transcript.jsonl")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func row(_ index: Int, input: Int = 100, model: String = "gemini-4-neon-high",
                     timestamp: String = "2026-01-10T00:00:00Z") -> String {
        """
        {"step_index":\(index),"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"\(timestamp)","model":"\(model)","input_tokens":\(input),"cache_read_tokens":42,"output_tokens":9,"thinking_tokens":5,"content":"private"}

        """
    }

    func testReattributeCachedStepsWithoutMixingSharedTranscript() async throws {
        let home = try root()
        let reader = AntigravityTokenReader()
        let a = Data([1]), b = Data([2])
        try write(row(1) + row(1, input: 101) + row(2, timestamp: "2026-01-10T00:00:30Z")
            + row(3, input: 7, timestamp: "2026-01-10T00:00:50Z")
            + row(4, model: "claude-opus-5-5-high"), home: home)
        let intervals: [LocalUsageScope.Interval] = [
            .init(owner: a, start: now.addingTimeInterval(-61), end: now.addingTimeInterval(-40)),
            .init(owner: b, start: now.addingTimeInterval(-20), end: now)
        ]
        let first = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now,
            attribution: .init(owner: a, intervals: intervals))
        XCTAssertEqual(first.lifetimeTokens, 110)
        XCTAssertEqual(first.unclassifiedTokens, 109)
        let second = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now,
            attribution: .init(owner: b, intervals: intervals))
        XCTAssertEqual(second.lifetimeTokens, 16)
        XCTAssertEqual(second.unclassifiedTokens, 109)
    }

    func testUsageCountsEachStepOnceByUTCDayWithoutChargingCacheThinkingOrThirdPartyTwice() async throws {
        let home = try root(), id = UUID().uuidString
        let reader = AntigravityTokenReader()
        let yesterday = row(1, input: 21, timestamp: "2026-01-10T08:59:59.500+09:00")
        let transcript = yesterday + row(2) + row(2, input: 101) + row(3, model: "claude-opus-5-5-high")
            + row(4, timestamp: "2026-01-11T00:00:00Z") + row(5, timestamp: "2023-03-24T00:00:00Z")
        try write(transcript, home: home, session: id, full: false)
        try write(transcript, home: home, session: id)
        try write(row(1, input: 1), home: home, full: false)
        let result = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(result.source, .antigravityLocal)
        XCTAssertEqual(result.days?.map(\.date), ["2026-01-09", "2026-01-10"])
        XCTAssertEqual(result.days?.map(\.tokens), [30, 120])
        XCTAssertEqual(result.lifetimeTokens, 150)
        XCTAssertEqual(result.peakDailyTokens, 120)
        let grid = AccountUsageCalendar(snapshot: result, now: now)
        XCTAssertEqual(grid.heatmap.count, 168)
        XCTAssertEqual(grid.heatmap.last?.tokens, 120)
        XCTAssertNil(grid.heatmap.first?.tokens)
    }

    func testTruncatedWriteReplacementAndRemovalDoNotDuplicateOrRetainOldSteps() async throws {
        let home = try root(), reader = AntigravityTokenReader()
        let url = try write(row(1) + String(row(2).prefix(80)), home: home)
        let partial = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(partial.lifetimeTokens, 109)
        try Data((row(1) + row(2)).utf8).write(to: url)
        for _ in 0..<2 {
            let advanced = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
            XCTAssertEqual(advanced.lifetimeTokens, 218)
        }
        try Data(row(1, input: 4).utf8).write(to: url, options: .atomic)
        let rewritten = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(rewritten.lifetimeTokens, 13)
        try FileManager.default.removeItem(at: url)
        let empty = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(empty.days, [])
        XCTAssertNil(empty.lifetimeTokens)
    }

    func testEmptyCompactUsesFullOnceThenPrefersARealZero() async throws {
        let home = try root(), id = UUID().uuidString
        let reader = AntigravityTokenReader()
        try write(row(1), home: home, session: id)
        try write("", home: home, session: id, full: false)
        let fallback = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(fallback.lifetimeTokens, 109)
        let zero = row(1, input: 0).replacingOccurrences(of: "\"output_tokens\":9", with: "\"output_tokens\":0")
        try write(zero, home: home, session: id, full: false)
        let compact = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(compact.lifetimeTokens, 0)
        XCTAssertFalse(compact.isPartial)
    }

    func testInvalidCountersBoundsAndLinksFailClosed() async throws {
        for bad in [row(1, input: -1), row(1, input: Int.max), row(1).replacingOccurrences(of: ":100,", with: ":true,")] {
            let home = try root()
            try write(bad, home: home)
            do {
                _ = try await AntigravityTokenReader().snapshot(home: home, email: email, since: .distantPast, now: now)
                XCTFail("Invalid counters must not be published")
            } catch {}
        }
        let source = try root(), destination = try root()
        let file = try write(row(1), home: source)
        let linked = try write("", home: destination)
        try FileManager.default.removeItem(at: linked)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: file)
        let ignored = try await AntigravityTokenReader().snapshot(home: destination, email: email, since: .distantPast, now: now)
        XCTAssertNil(ignored.lifetimeTokens)
        for reader in [AntigravityTokenReader(maximumBytes: 3), AntigravityTokenReader(maximumFiles: 0)] {
            do {
                _ = try await reader.snapshot(home: source, email: email, since: .distantPast, now: now)
                XCTFail("No partial totals on a resource limit")
            } catch {}
        }
    }

    func testCompactTranscriptAndPartialResultsPreserveValidCountsWithoutUsingAnUnboundedFallback() async throws {
        let home = try root(), id = UUID().uuidString
        let reader = AntigravityTokenReader(maximumBytes: 110_000, maximumLine: 512)
        let large = String(repeating: "x", count: 90_000) + "\n"
        try write(large + large, home: home, session: id)
        try write(row(1), home: home, session: id, full: false)
        let compact = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertFalse(compact.isPartial)
        XCTAssertEqual(compact.lifetimeTokens, 109)
        try write(row(1, input: 1) + large + row(2, input: -1) + "{\"input_tokens\":bad}\n" + row(3), home: home)
        try write(large + large, home: home)
        for _ in 0..<2 {
            let partial = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
            XCTAssertTrue(partial.isPartial)
            XCTAssertEqual(partial.lifetimeTokens, 228)
        }
    }

    func testFutureStepsBecomeVisibleWhenTheirTimestampArrivesWithoutRewritingTheFile() async throws {
        let home = try root(), reader = AntigravityTokenReader()
        try write(row(1, timestamp: "2026-01-10T00:02:00Z"), home: home)
        let before = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        let after = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now.addingTimeInterval(60))
        XCTAssertNil(before.lifetimeTokens)
        XCTAssertEqual(after.lifetimeTokens, 109)
    }

    func testCompleteZeroIsDifferentFromUnreadablePartialZero() async throws {
        let home = try root(), reader = AntigravityTokenReader()
        try write(row(1, input: 0).replacingOccurrences(of: "\"output_tokens\":9", with: "\"output_tokens\":0"), home: home)
        let zero = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(zero.lifetimeTokens, 0)
        XCTAssertFalse(zero.isPartial)
        try write(row(1, input: -1), home: home)
        do {
            _ = try await reader.snapshot(home: home, email: email, since: .distantPast, now: now)
            XCTFail("Cannot claim a total of zero after a failed scan")
        } catch {}
    }

    func testLateTierAndQuotaCannotRestoreADisconnectedLogin() async {
        let (started, event) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let state = AntigravityLocalData(readTier: {
            event.yield(())
            event.finish()
            _ = resume.wait(timeout: .now() + 3)
            return "Google AI Pro"
        })
        let ticket = state.generation, account = email
        let pending = Task.detached { state.plan(for: account, generation: ticket) }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        state.signedOut()
        resume.signal()
        let stale = await pending.value
        XCTAssertNil(stale)
        XCTAssertFalse(state.verified(account, generation: ticket))
        XCTAssertNil(state.beginRead(account, generation: ticket))
        XCTAssertNil(state.scope)
    }

    func testLoginChangeInvalidatesEarlierUsageAndPlan() async throws {
        let state = AntigravityLocalData(readTier: { " Google AI Pro\n" })
        let home = try root()
        try write(row(1), home: home)
        state.verified(email, now: now)
        XCTAssertEqual(state.plan(for: email, now: now), "Google AI Pro")
        XCTAssertEqual(state.scope?.since, .distantPast)
        let original = try await state.tokens.snapshot(home: home, email: email, since: .distantPast, now: now)
        XCTAssertEqual(original.lifetimeTokens, 109)
        let oldReader = state.tokens
        state.signedOut()
        XCTAssertFalse(oldReader === state.tokens)
        state.verified(email, now: now)
        XCTAssertEqual(state.scope?.since, .distantPast)
        state.verified("new@example.invalid", now: now)
        let changed = try XCTUnwrap(state.scope)
        let filtered = try await state.tokens.snapshot(home: home, email: changed.email, since: changed.since, now: now)
        XCTAssertNil(filtered.lifetimeTokens)
        state.signedOut(matching: email)
        XCTAssertEqual(state.scope, changed)
        state.signedOut()
        XCTAssertNil(state.scope)
        XCTAssertNil(AntigravityLocalData.validTier(email))
        XCTAssertNil(AntigravityLocalData.validTier("text\nnot a tier"))
    }

    func testSessionsUseRecentSummaryMetadataAndIgnorePrivateFieldsStaleOrStoppedRows() async throws {
        let home = try root(), running = UUID().uuidString, waiting = UUID().uuidString, child = UUID().uuidString
        let url = home.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let create = """
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,
              status TEXT,not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT,title TEXT,preview TEXT);
            INSERT INTO conversation_summaries VALUES
              ('\(running)','','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:00.123456+00:00',0,4,'빌드 확인','secret'),
              ('\(waiting)','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:10.000000+00:00',0,2,'/private/file','secret'),
              ('\(child)','\(running)','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:00+00:00',0,2,'secret','secret'),
              ('\(UUID())','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',1,4,'',''),
              ('\(UUID())','','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-09 20:00:00+00:00',0,4,'',''),
              ('\(UUID())','','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-11 00:00:00+00:00',0,4,'',''),
              ('\(UUID())','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,0,'',''),
              ('invalid','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,1,'','');
            """
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        try write(row(1), home: home, session: running, full: false)
        let result = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now)
        XCTAssertEqual(result.state, .available)
        XCTAssertEqual(result.sessions.map(\.id), [running, waiting])
        XCTAssertEqual(result.sessions.map(\.title), ["빌드 확인", "Antigravity CLI"])
        XCTAssertEqual(result.sessions.map(\.status), [.working, .waiting])
        XCTAssertEqual(result.sessions.first?.agents.first?.id, child)
        XCTAssertEqual(result.sessions.first?.model, "Gemini-4-Neon-High")
        XCTAssertFalse(String(describing: result).contains("secret"))
        XCTAssertEqual(AntigravitySessions.read(home: home, accountID: "C2", since: now, now: now).state, .empty)
    }

    func testRunningFirstTurnRequiresRecentLogWhenSummaryHasNotCommittedItsFirstStep() throws {
        let home = try root(), active = UUID().uuidString, stale = UUID().uuidString
        let url = home.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let create = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,
              status TEXT,not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT);
            INSERT INTO conversation_summaries VALUES
              ('\(active)','','CASCADE_RUN_STATUS_RUNNING',1,'0001-01-01 00:00:00+00:00',0,0),
              ('\(stale)','','CASCADE_RUN_STATUS_RUNNING',1,NULL,0,0),
              ('\(UUID())','','CASCADE_RUN_STATUS_RUNNING',1,NULL,0,0);
            """
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        let input = "{\"source\":\"USER\"}\n"
        let activeLog = try write(input, home: home, session: active, full: false)
        let previousLog = try write(input, home: home, session: stale, full: false)
        for (url, age) in [(activeLog, 10.0), (previousLog, 901.0)] {
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let recent = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now)
        XCTAssertEqual(recent.sessions.map(\.id), [active])
        XCTAssertEqual(recent.sessions.first?.status, .working)
        XCTAssertNil(recent.sessions.first?.model)
        XCTAssertEqual(AntigravitySessions.read(home: home, accountID: "C2", since: now, now: now).state, .empty)
    }

    func testRecentDescendantsNeverBecomeRootsAndClosedIndexStaysUnchanged() throws {
        let home = try root(), old = UUID().uuidString, child = UUID().uuidString
        let nested = UUID().uuidString, leaf = UUID().uuidString, cycle = UUID().uuidString
        let url = home.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let create = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,
              status TEXT,not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT);
            INSERT INTO conversation_summaries VALUES
              ('\(old)','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-09 22:40:00+00:00',0,3),
              ('\(child)','\(old)','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,4),
              ('\(nested)','\(child)','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:01+00:00',0,4),
              ('\(leaf)','\(nested)','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:02+00:00',0,3),
              ('\(cycle)','\(cycle)','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,1);
            """
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let before = try FileManager.default.contentsOfDirectory(atPath: home.path).sorted()
        let result = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now)
        XCTAssertEqual(result.state, .empty)
        XCTAssertTrue(result.sessions.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path).sorted(), before)
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE conversation_summaries SET last_modified_time='2026-01-09 23:46:01+00:00' WHERE conversation_id='\(old)'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        let shown = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now)
        XCTAssertEqual(shown.sessions.map(\.id), [old])
        let session = try XCTUnwrap(shown.sessions.first)
        XCTAssertEqual(session.status, .working)
        XCTAssertEqual(Set(session.agents.map(\.id)), [child, nested, leaf])
        XCTAssertEqual(session.agents.first(where: { $0.id == leaf })?.parentThreadID, nested)
        XCTAssertEqual(session.lastActivityAt, now.addingTimeInterval(-899))
        let expired = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now.addingTimeInterval(1))
        XCTAssertEqual(expired.state, .empty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path).sorted(), before)
    }

    func testGeminiFollowsOnlyMainTitleAndNeverPromotesDetachedChildren() throws {
        let home = try root(), id = UUID().uuidString
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,
                status TEXT,not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT,
                title TEXT,preview TEXT,non_top_level INT,nesting_depth INT);
            INSERT INTO conversation_summaries VALUES
              ('\(id)',NULL,'CASCADE_RUN_STATUS_RUNNING',1,'2026-01-09 23:46:00.500+00:00',0,4,'초기 이름','private',0,0),
              ('\(UUID())','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,2,'독립 아님','private',1,0),
              ('\(UUID())','','CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,2,'하위','private',0,1),
              ('\(UUID())','\(UUID())','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:01+00:00',0,3,'누락','private',0,1);
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        func read(_ delta: Double = 0) -> SessionActivitySnapshot {
            AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast,
                                     now: now.addingTimeInterval(delta))
        }
        XCTAssertEqual(read().sessions.map(\.title), ["초기 이름"])
        XCTAssertEqual(sqlite3_exec(db, "UPDATE conversation_summaries SET title='배포 절차 개선' WHERE conversation_id='\(id)'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(read().sessions.map(\.title), ["배포 절차 개선"])
        XCTAssertEqual(read().sessionID, id)
        XCTAssertEqual(read(0.5).state, .empty)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE conversation_summaries SET last_modified_time='2026-01-10 00:01:01+00:00' WHERE conversation_id='\(id)'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(read(1).sessionID, id)
    }

    func testGeminiInitialNameIsShortDetailOnlyAndYieldsToTheMainTitle() throws {
        let home = try root(), id = UUID().uuidString
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,status TEXT,
              not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT,title TEXT,preview TEXT,spawner_conversation_id TEXT);
            INSERT INTO conversation_summaries VALUES
              ('\(id)',NULL,'CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,4,NULL,'설치 절차 확인'||char(10)||'private',NULL),
              ('\(UUID())','\(id)','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:02+00:00',0,2,'','child input',NULL),
              ('\(UUID())',NULL,'CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:03+00:00',0,2,'','spawned','\(id)');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        func read(_ detail: Bool) -> SessionActivitySnapshot {
            AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now, forDetail: detail)
        }
        XCTAssertEqual(read(false).sessions.map(\.title), ["Antigravity CLI"])
        let first = read(true)
        XCTAssertEqual(first.sessions.map(\.title), ["설치 절차 확인"])
        XCTAssertEqual(first.sessions.first?.agents.map(\.taskName), ["Gemini 에이전트"])
        XCTAssertFalse(String(describing: first).contains("private"))
        XCTAssertFalse(String(describing: read(false)).contains("설치 절차 확인"))
        XCTAssertEqual(sqlite3_exec(db, "UPDATE conversation_summaries SET preview='secret value' WHERE conversation_id='\(id)'", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(read(true).sessions.first?.title, "Antigravity CLI")
        XCTAssertEqual(sqlite3_exec(db, "UPDATE conversation_summaries SET title='설치 오류 분석' WHERE conversation_id='\(id)'", nil, nil, nil), SQLITE_OK)
        for detail in [true, false] {
            let latest = read(detail)
            XCTAssertEqual(latest.sessions.map(\.title), ["설치 오류 분석"])
            XCTAssertEqual(latest.sessionID, first.sessionID)
            XCTAssertEqual(latest.sessions.first?.lastActivityAt, first.sessions.first?.lastActivityAt)
        }
    }

    func testGeminiBlankAndAbsentTitleUseOnlyTheDetailFallback() throws {
        let home = try root(), id = UUID().uuidString
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,status TEXT,
              not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT,preview TEXT);
            INSERT INTO conversation_summaries VALUES
              ('\(id)',NULL,'CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,2,'이름 변경');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        for command in ["SELECT 1", "ALTER TABLE conversation_summaries ADD COLUMN title TEXT",
                        "UPDATE conversation_summaries SET title=char(9,10,13,32)"] {
            XCTAssertEqual(sqlite3_exec(db, command, nil, nil, nil), SQLITE_OK)
            for detail in [true, false] {
                let state = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now, forDetail: detail)
                XCTAssertEqual(state.sessions.map(\.title), [detail ? "이름 변경" : "Antigravity CLI"])
            }
        }
    }

    func testGeminiInitialNameFailsClosedOnSensitiveAndStructuredInputs() {
        for input in ["", " ", "/private/tmp", "key=abcd", "name@example.invalid", "https://example.invalid",
                      "전화 010-0000-0000", "API key abcd", "token 123", "암호 확인", "Authorization Basic abc",
                      "비밀번호 1234", "ghp_example", "0123456789abcdef0123456789abcdef", "결과\u{202E}확인",
                      "project.invalid", "password test", "Bearer abcd", "-----BEGIN PRIVATE KEY-----"] {
            XCTAssertNil(AntigravitySessions.initialName(input))
        }
        XCTAssertEqual(AntigravitySessions.initialName("새 빌드 검사\n비밀번호 1234"), "새 빌드 검사")
        XCTAssertEqual(AntigravitySessions.initialName(String(repeating: "가", count: 80)),
                       String(repeating: "가", count: 31) + "…")
    }

    func testGeminiRecentRootSurvivesManyOrphansAndUncommittedRows() throws {
        let home = try root(), id = UUID().uuidString
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(home.appendingPathComponent("conversation_summaries.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let create = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE conversation_summaries(conversation_id TEXT,parent_conversation_id TEXT,status TEXT,
              not_fully_idle INT,last_modified_time TEXT,killed INT,step_count INT);
            INSERT INTO conversation_summaries VALUES ('\(id)',NULL,'CASCADE_RUN_STATUS_IDLE',0,'2026-01-10 00:00:00+00:00',0,2);
            """
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        for _ in 0..<130 {
            let more = """
                INSERT INTO conversation_summaries VALUES
                  ('\(UUID())',NULL,'CASCADE_RUN_STATUS_RUNNING',1,NULL,0,0),
                  ('\(UUID())','\(UUID())','CASCADE_RUN_STATUS_RUNNING',1,'2026-01-10 00:00:39+00:00',0,1);
                """
            XCTAssertEqual(sqlite3_exec(db, more, nil, nil, nil), SQLITE_OK)
        }
        let result = AntigravitySessions.read(home: home, accountID: "C2", since: .distantPast, now: now, forDetail: true)
        XCTAssertEqual(result.sessions.map(\.id), [id])
        XCTAssertEqual(result.sessions.map(\.title), ["Antigravity CLI"])
    }

    func testMissingIndexDoesNotCreateAFileAndInvalidIndexIsUnavailable() async throws {
        let home = try root()
        XCTAssertEqual(AntigravitySessions.read(home: home, accountID: "C1", since: .distantPast).state, .empty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
        try Data("invalid".utf8).write(to: home.appendingPathComponent("conversation_summaries.db"))
        XCTAssertEqual(AntigravitySessions.read(home: home, accountID: "C1", since: .distantPast).state, .unavailable)
    }
}
