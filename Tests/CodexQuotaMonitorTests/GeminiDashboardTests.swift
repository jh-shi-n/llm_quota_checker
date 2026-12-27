import Foundation
import XCTest
@testable import ProviderAntigravity
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure
@testable import QuotaUI

private final class GeminiCommandFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = [[String]]()
    let login: String
    let output: String
    init(login: String = "test@example.invalid", output: String = """
        {"status":"SUCCESS","num_turns":1,"usage":{"input_tokens":20,"output_tokens":4,"total_tokens":24}}
        """) {
        self.login = login
        self.output = output
    }

    func run(_ arguments: [String]) throws -> Data {
        lock.withLock { calls.append(arguments) }
        if arguments == ["login", "--status"] { return Data("Signed in as \(login) (Google OAuth).".utf8) }
        if arguments == ["models"] {
            return Data("claude-opus-5-5-low\tClaude\ngemini-4-neon-high\tNeon\ngemini-4-hydrogen-low\tHydrogen".utf8)
        }
        if arguments.contains("--print") { return Data(output.utf8) }
        throw AntigravityCLI.Failure.command
    }
    var commands: [[String]] { lock.withLock { calls } }
}

@MainActor
final class GeminiDashboardTests: XCTestCase {

    func testWeeklyOnlyPingRequiresAnUnambiguousReportedWeek() async {
        let cli = GeminiCommandFixture()
        let adapter = AntigravityAdapter(config: config, run: cli.run)
        var weekly = account
        weekly.primaryUsedPercent = nil
        weekly.secondaryWindowMinutes = 10080
        for kind in ["duplicate", "missing", "exhausted", "unknownPeriod"] {
            var state = weekly
            if kind == "duplicate" { state.ambiguousPingQuota = true }
            if kind == "missing" { state.secondaryUsedPercent = nil }
            if kind == "exhausted" { state.secondaryRemainingPercent = 0 }
            if kind == "unknownPeriod" { state.secondaryWindowMinutes = nil }
            let blocked = await adapter.ping(selection: .automatic, expected: state)
            XCTAssertEqual(blocked.failureCategory, .rateLimited, kind)
            XCTAssertFalse(UsageWindowProbeSection(account: state).canRun, kind)
        }
        XCTAssertTrue(cli.commands.isEmpty)
        XCTAssertTrue(UsageWindowProbeSection(account: weekly).canRun)
        for reason in ["stale", "missing", "pending"] {
            var cached = weekly
            if reason == "stale" { cached.lastUpdated = Date().addingTimeInterval(-60) }
            if reason == "missing" { cached.lastUpdated = nil }
            if reason == "pending" { cached.isWaitingForRefresh = true }
            let result = await adapter.ping(selection: .automatic, expected: cached)
            XCTAssertFalse(result.isSuccess, reason)
        }
        XCTAssertTrue(cli.commands.isEmpty)
        let sent = await adapter.ping(selection: .automatic, expected: weekly)
        XCTAssertTrue(sent.isSuccess)
        XCTAssertEqual(cli.commands.filter { $0.contains("--print") }.count, 1)
    }

    private var config: AccountConfig {
        AccountConfig(id: "C2", home: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli"), position: .left, provider: .antigravity)
    }

    private var account: AccountSnapshot {
        AccountSnapshot(id: "C2", email: "test@example.invalid", planType: "Google AI Pro",
                        primaryUsedPercent: 0, secondaryUsedPercent: 22, lastUpdated: Date(),
                        status: .normal, provider: .antigravity)
    }

    func testTierAndCurrentLoginBadgeDoNotReuseOtherProviderPlans() async throws {
        XCTAssertEqual(account.planTier.displayName, "AI Pro")
        XCTAssertEqual(account.planTier.rank, .pro)
        XCTAssertEqual(PlanTier(provider: .antigravity, code: "GOOGLE_AI_ULTRA").rank, .max)
        XCTAssertEqual(PlanTier(provider: .antigravity, code: "Google AI Plus").rank, .plus)
        XCTAssertEqual(PlanTier(provider: .antigravity, code: "Free").rank, .free)
        XCTAssertEqual(PlanTier(provider: .antigravity, code: nil).displayName, "등급 미확인")
        XCTAssertEqual(PlanTier(provider: .codex, code: "pro").displayName, "프로")
        let report = Data("""
            {"status":"SUCCESS","command":{"name":"usage","data":{"plan_tier":"Google AI Ultra","groups":[
                {"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"2026-04-01T05:00:00Z"},
                            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-04-07T05:00:00Z"}]}
            ]}}}
            """.utf8)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-04-01T00:00:00Z"))
        let snapshot = try UsageReport.snapshot(report, accountID: "C2", email: "test@example.invalid", now: now)
        XCTAssertEqual(snapshot.planTier.rank, .max)
        XCTAssertNil(snapshot.primaryResetAt)
        XCTAssertNotNil(snapshot.secondaryResetAt)
        XCTAssertEqual(snapshot.primaryRemainingPercent, 100)
        let slowRead = try UsageReport.snapshot(report, accountID: "C2", email: "test@example.invalid",
                                                now: now.addingTimeInterval(5), requestedAt: now.addingTimeInterval(-2))
        XCTAssertNil(slowRead.primaryResetAt)
        let afterPing = try UsageReport.snapshot(report, accountID: "C2", email: "test@example.invalid",
                                                 now: now.addingTimeInterval(10), requestedAt: now.addingTimeInterval(4))
        XCTAssertEqual(afterPing.primaryResetAt, now.addingTimeInterval(18_000))
    }

    func testExplicitModelMustExistInTheFreshGeminiList() async {
        let cli = GeminiCommandFixture()
        let adapter = AntigravityAdapter(config: config, run: cli.run)
        for name in ["gpt-sample", "gemini-removed", "gemini-4-neon-high\n"] {
            let result = await adapter.ping(selection: .fixed(slug: name), expected: account)
            XCTAssertEqual(result.failureCategory, .modelUnavailable)
        }
        let result = await adapter.ping(selection: .fixed(slug: "gemini-4-neon-high"), expected: account)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.commandMetadata.modelIdentifier, "gemini-4-neon-high")
        XCTAssertEqual(AntigravityAdapter.availableModels(Data("gemini-a\ngemini-a\ngemini-b-orchestrator\nclaude-low\ngemini-b".utf8)), ["gemini-a", "gemini-b"])
    }

    func testPingUsesOnlyAvailableGeminiModelAndChecksLoginOnBothSides() async throws {
        let cli = GeminiCommandFixture()
        let adapter = AntigravityAdapter(config: config, run: cli.run)
        let anchor = try XCTUnwrap(adapter.windowAnchor)
        let result = await anchor.ping(selection: .automatic, expected: account)
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.usage?.totalTokens, 24)
        XCTAssertNotNil(result.executedAt)
        XCTAssertEqual(result.commandMetadata.modelIdentifier, "gemini-4-hydrogen-low")
        let calls = cli.commands
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(calls.first, ["models"])
        XCTAssertEqual(calls.filter { $0 == ["login", "--status"] }.count, 2)
        let prompt = try XCTUnwrap(calls.first { $0.contains("--print") })
        XCTAssertTrue(prompt.contains("--sandbox"))
        XCTAssertTrue(prompt.contains("--no-server"))
        XCTAssertFalse(prompt.contains("--mode"))
        XCTAssertTrue(prompt.contains("--disable-slash-commands"))
        XCTAssertTrue(prompt.contains("gemini-4-hydrogen-low"))
        XCTAssertFalse(prompt.contains("gpt-sample"))
        XCTAssertFalse(prompt.contains("--dangerously-skip-permissions"))
        XCTAssertNil(AntigravityAdapter.pingModel(Data("claude-low\n--evil\ngemini-pro-orchestrator-low".utf8)))
    }

    func testGeminiRequiresAReplyOrPositiveUsageAfterSuccess() async {
        for (text, accepted) in [
            ("", false),
            (" \n", false),
            (#"{"status":"SUCCESS","num_turns":1}"#, false),
            (#"{"status":"SUCCESS","num_turns":1,"response":" ","usage":{"total_tokens":0}}"#, false),
            (#"{"status":"SUCCESS","num_turns":1,"response":"SECRET_REPLY"}"#, true),
            (#"{"status":"SUCCESS","num_turns":1,"usage":{"total_tokens":28}}"#, true)
        ] {
            let cli = GeminiCommandFixture(output: text)
            let result = await AntigravityAdapter(config: config, run: cli.run).ping(selection: .automatic, expected: account)
            XCTAssertEqual(result.isSuccess, accepted)
            XCTAssertEqual(result.failureCategory, accepted ? nil : .emptyResponse)
            XCTAssertNotNil(result.executedAt)
            XCTAssertFalse(String(describing: result).contains("SECRET_REPLY"))
        }
    }

    func testGeminiFailureToStartPrintDoesNotCreateAnExecution() async {
        let cli = GeminiCommandFixture()
        let adapter = AntigravityAdapter(config: config, run: { args in
            if args.contains("--print") { throw AntigravityCLI.Failure.missing }
            return try cli.run(args)
        })
        let result = await adapter.ping(selection: .automatic, expected: account)
        XCTAssertNil(result.executedAt)
        XCTAssertEqual(result.failureCategory, .executableUnavailable)
    }

    func testGeminiCancellationCountsOnlyAfterThePrintProcessLaunches() async {
        for shouldLaunch in [false, true] {
            let cli = GeminiCommandFixture()
            let adapter = AntigravityAdapter(config: config, run: cli.run, runPing: { args, launch in
                XCTAssertTrue(args.contains("--print"))
                if shouldLaunch { launch() }
                throw CancellationError()
            })
            let result = await adapter.ping(selection: .automatic, expected: account)
            XCTAssertTrue(result.isCancelled)
            XCTAssertEqual(result.executedAt != nil, shouldLaunch)
            XCTAssertNil(result.usage)
        }
    }

    func testAccountAndModelFailuresNeverFallThroughToAnotherService() async {
        let cli = GeminiCommandFixture(login: "other@example.invalid")
        let adapter = AntigravityAdapter(config: config, run: cli.run)
        let changed = await adapter.ping(selection: .automatic, expected: account)
        XCTAssertEqual(changed.failureCategory, .authenticationFailure)
        XCTAssertNil(changed.executedAt)
        XCTAssertFalse(cli.commands.contains { $0.contains("--print") })
        var incomplete = account
        incomplete.primaryRemainingPercent = nil
        let unavailable = await adapter.ping(selection: .automatic, expected: incomplete)
        XCTAssertEqual(unavailable.failureCategory, .rateLimited)
        var stale = account
        stale.connectionID = UUID()
        let replaced = await adapter.ping(selection: .automatic, expected: stale)
        XCTAssertEqual(replaced.failureCategory, .notConfigured)
        let failed = GeminiCommandFixture(output: #"{"status":"FAILED","num_turns":1,"response":"hidden"}"#)
        let rejection = await AntigravityAdapter(config: config, run: failed.run).ping(selection: .automatic, expected: account)
        XCTAssertEqual(rejection.failureCategory, .commandFailure)
        let bad = GeminiCommandFixture(output: #"{"status":"SUCCESS","num_turns":0}"#)
        let result = await AntigravityAdapter(config: config, run: bad.run).ping(selection: .automatic, expected: account)
        XCTAssertEqual(result.failureCategory, .malformedOutput)
        XCTAssertNotNil(result.executedAt)
        XCTAssertFalse(result.userMessage.contains("Codex"))
    }

    func testTokenReadStopsAndClearsMemoryWhenCLILoginChangesBeforeScan() async throws {
        let local = AntigravityLocalData(readTier: { nil })
        local.verified(try XCTUnwrap(account.email))
        let cli = GeminiCommandFixture(login: "new@example.invalid")
        let adapter = AntigravityAdapter(config: config, run: cli.run, local: local)
        guard case .failure(.cancelled) = await adapter.tokenUsage(expectedEmail: account.email) else {
            return XCTFail("Do not scan another login's folder")
        }
        XCTAssertEqual(cli.commands, [["login", "--status"]])
        XCTAssertNil(local.scope)
        let sessions = await adapter.sessionActivity()
        XCTAssertEqual(sessions.state, .unavailable)
    }

    func testIndependentOptInSurvivesV3ReloadAndFailedSave() async throws {
        let suite = "GeminiDashboard." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let file = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        let preferences = PreferencesStore(userDefaults: defaults, configurationFile: file)
        preferences.updateAutomaticResetPing(true)
        XCTAssertFalse(preferences.automaticPingEnabled(for: .antigravity))
        preferences.updateAutomaticResetPing(true, for: .antigravity)
        let next = PreferencesStore(userDefaults: defaults, configurationFile: file)
        XCTAssertTrue(next.automaticPingEnabled(for: .antigravity))
        XCTAssertTrue(next.automaticPingEnabled(for: .codex))
        XCTAssertFalse(next.automaticPingEnabled(for: .claude))
        next.updateAutomaticResetPing(false, for: .codex)
        XCTAssertTrue(next.automaticPingEnabled(for: .antigravity))
        XCTAssertFalse(next.automaticResetPingEnabled)
        try Data("invalid".utf8).write(to: file.fileURL)
        next.updateAutomaticResetPing(false, for: .antigravity)
        XCTAssertNotNil(next.persistenceError)
        XCTAssertTrue(next.automaticPingEnabled(for: .antigravity))
    }

    func testTransientLoginDoesNotWriteSQLiteOrDisplayOtherAccountsCounters() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = SQLiteAccountTokenUsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let store = AccountTokenUsageStore(repository: db)
        let usage = try AccountTokenUsage(result: .object(["summary": .object(["lifetimeTokens": .number(20)])]),
                                          accountEmail: account.email, source: .antigravityLocal)
        store.loader = { _ in .success(usage) }
        let homes = ["C2": config.home]
        store.restore(accounts: [account], homes: homes)
        await store.refresh(for: account)?.value
        XCTAssertEqual(store.snapshot(for: account), usage)
        XCTAssertNil(try db.load(home: config.home.path))
        store.restore(accounts: [], homes: [:])
        XCTAssertNil(store.snapshot(for: account))
        store.restore(accounts: [account], homes: homes)
        await store.refresh(for: account)?.value
        XCTAssertEqual(store.snapshot(for: account), usage)
        store.loader = { _ in .failure(.cancelled) }
        await store.refresh(for: account, force: true)?.value
        XCTAssertNil(store.snapshot(for: account))
        store.loader = { _ in .success(usage) }
        await store.refresh(for: account, force: true)?.value
        XCTAssertEqual(store.snapshot(for: account), usage)
        var changed = account
        changed.email = "different@example.invalid"
        store.restore(accounts: [changed], homes: homes)
        XCTAssertNil(store.snapshot(for: changed))
        XCTAssertNil(store.snapshot(for: account))
        await store.refresh(for: changed)?.value
        XCTAssertNil(store.snapshot(for: changed))
        var other = account
        other.provider = .claude
        await store.refresh(for: other)?.value
        XCTAssertNil(store.snapshot(for: other))
    }

    private func parse(_ text: String, components: [String] = ["API", "Multimodal Live API", "Google AI Studio"],
                       classes: [String] = ["status", "status-large", "operational"]) throws -> GeminiAPIStatus.Report {
        try GeminiAPIStatus.parse(JSONSerialization.data(withJSONObject: [
            "classes": classes, "components": components, "headline": text
        ]))
    }

    func testIncompleteOrInvalidDashboardCannotBecomeHealthy() throws {
        XCTAssertThrowsError(try parse("All Systems Operational", components: ["Google AI Studio"]))
        XCTAssertThrowsError(try parse("All Systems Operational", components: ["API", "Google AI Studio"]))
        let names = ["API", "Multimodal Live API", "Google AI Studio"]
        for extra in [" API ", "", "  ", "test\nline", String(repeating: "a", count: 100)] {
            XCTAssertThrowsError(try parse("All Systems Operational", components: names + [extra]))
        }
        XCTAssertThrowsError(try parse("All Systems Operational", classes: []))
        XCTAssertThrowsError(try parse("Major outage"))
        for text in ["No incidents", "Partial outage resolved", "Maintenance completed", "Not experiencing issues",
                     "No degraded performance", "No elevated error rates", "No  elevated\nerror rate", "Not degraded",
                     "No known active incidents", "Service restored after outage", "All systems operational after incident"] {
            XCTAssertThrowsError(try parse(text, classes: ["status", "status-large"]))
        }
        XCTAssertThrowsError(try parse("Loading"))
        XCTAssertEqual(try parse("All Systems Operational", components: names + ["Extra"]).services, names + ["Extra"])
    }

    func testHealthyDashboardUsesClaudeStyleIssueAndNormalCards() async throws {
        let report = try parse("All Systems Operational")
        XCTAssertEqual(report.status, .operational)
        let store = OpenAIServiceStatusStore(fetchSnapshot: {
            .init(checkedAt: Date(), serviceNames: report.services, overallStatus: report.status.rawValue)
        })
        await store.refresh().value
        let snapshot = try XCTUnwrap(store.snapshot)
        XCTAssertFalse(snapshot.hasIssues)
        let details = OpenAIServiceStatusDetails(snapshot: snapshot, provider: .antigravity)
        XCTAssertEqual(details.statusHeadline, "모든 서비스 정상 · 3개 기능")
        XCTAssertEqual(details.statusGroups.map(\.title), ["이슈", "정상"])
        XCTAssertEqual(details.statusGroups.map(\.rows.count), [0, 3])
        XCTAssertEqual(details.statusGroups.last?.rows.map(\.title), [
            "Gemini - API", "Gemini - Multimodal Live API", "Gemini - Google AI Studio"
        ])
        XCTAssertEqual(details.statusGroups.last?.rows.map(\.component.statusText), ["정상", "정상", "정상"])
    }

    func testGeneralAlertDoesNotInventAffectedOrHealthyServices() throws {
        for (headline, status) in [("Partial outage", GeminiAPIStatus.partial), ("Major Outage", .outage),
                                   ("Degraded Performance", .degraded), ("Under maintenance", .maintenance),
                                   ("We are working to resolve the issues", .incident),
                                   ("Investigating an issue", .incident), ("Unresolved incident", .incident),
                                   ("Elevated error rates", .incident), ("Investigating disruptions, no ETA", .incident)] {
            let report = try parse(headline, classes: ["status", "status-large"])
            XCTAssertEqual(report.status, status)
            let snapshot = OpenAIServiceStatusSnapshot(checkedAt: Date(), serviceNames: report.services,
                                                       overallStatus: report.status.rawValue)
            XCTAssertTrue(snapshot.hasIssues)
            XCTAssertTrue(snapshot.affectedComponents.isEmpty)
            let details = OpenAIServiceStatusDetails(snapshot: snapshot, provider: .antigravity)
            XCTAssertTrue(details.statusHeadline.contains("영향 범위 미확인"))
            XCTAssertEqual(details.statusGroups.map(\.title), ["이슈", "개별 상태 미확인"])
            XCTAssertEqual(details.statusGroups.last?.rows.map(\.statusText), ["미확인", "미확인", "미확인"])
        }
    }

    /// 초기 조회 실패와 직전 장애·정상 결과가 있는 갱신 실패의 아이콘·접근성 확인
    func testFailedRefreshUsesUnknownBadgeAndDescribesLastReport() async throws {
        let report = try parse("All Systems Operational")
        let empty = OpenAIServiceStatusStore(fetch: { throw URLError(.timedOut) })
        let initial = OpenAIServiceStatusBadge(store: empty, provider: .antigravity)
        XCTAssertTrue(initial.accessibilityLabel.contains("미확인"))
        await empty.refresh().value
        XCTAssertNil(initial.iconHasIssues)
        XCTAssertTrue(initial.accessibilityLabel.contains("조회 실패"))
        for (status, label) in [("operational", "정상"), ("partial_outage", "부분 장애")] {
            let snapshot = OpenAIServiceStatusSnapshot(checkedAt: Date(), serviceNames: report.services, overallStatus: status)
            let store = OpenAIServiceStatusStore(snapshot: snapshot, fetch: { throw URLError(.timedOut) })
            let badge = OpenAIServiceStatusBadge(store: store, provider: .antigravity)
            XCTAssertEqual(badge.iconHasIssues, status != "operational")
            await store.refresh().value
            XCTAssertNil(badge.iconHasIssues)
            XCTAssertTrue(badge.accessibilityLabel.contains("최근 갱신 실패"))
            XCTAssertTrue(badge.accessibilityLabel.contains(label))
            XCTAssertEqual(store.snapshot, snapshot)
        }
    }

    func testSpecificIssueGoesAboveHealthyServices() {
        let components = [
            OpenAIServiceComponent(id: "studio", name: "Google AI Studio", status: "operational"),
            OpenAIServiceComponent(id: "api", name: "API", status: "partial_outage")
        ]
        let details = OpenAIServiceStatusDetails(snapshot: .init(checkedAt: Date(), components: components),
                                                  provider: .antigravity)
        XCTAssertEqual(details.statusGroups.map(\.title), ["이슈", "정상"])
        XCTAssertEqual(details.statusGroups.first?.rows.map(\.title), ["Gemini - API"])
        XCTAssertEqual(details.statusGroups.last?.rows.map(\.title), ["Gemini - Google AI Studio"])
        XCTAssertEqual(details.statusHeadline, "1개 기능에 알림이 있습니다.")
    }

    func testIsolatedDashboardStore() {
        let other = OpenAIServiceStatusStore()
        let gemini = OpenAIServiceStatusStore()
        let services = DashboardServices(statuses: [.antigravity: gemini])
        let view = AccountDetailView(services: services, account: account, serviceStatus: other)
        XCTAssertTrue(view.serviceStatus === gemini)
        XCTAssertNil(AccountDetailView(services: DashboardServices(), account: account, serviceStatus: other).serviceStatus)
    }
}
