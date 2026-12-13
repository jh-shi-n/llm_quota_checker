@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import ProviderCodex
@testable import QuotaUI
import Foundation
import XCTest

final class TokenUsageTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private var referenceDate: Date {
        calendar.date(from: DateComponents(
            year: 2026,
            month: 8,
            day: 30,
            hour: 15,
            minute: 30
        ))!
    }

    /// UTC 날짜 폴더와 로컬 날짜가 다른 경우의 당일 집계 및 미래 이벤트 제외 검증
    func testProviderUsesEventDatesAcrossUTCFolderBoundaries() async throws {
        for offset in [-12, -7, 9, 14] {
            for timestamp in ["2026-10-23T00:30:00Z", "2026-10-23T23:30:00Z"] {
                let home = try makeHome()
                defer { try? FileManager.default.removeItem(at: home) }
                let reference = try XCTUnwrap(ISO8601DateFormatter().date(from: timestamp))
                var localCalendar = calendar
                localCalendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: offset * 3600))
                try writeRollout(in: home, date: reference, name: "utc-folder.jsonl", lines: [
                    "{\"timestamp\":\"\(timestamp)\",\"type\":\"token_count\",\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}",
                    #"{"timestamp":"2026-10-25T00:30:00Z","type":"token_count","usage":{"input_tokens":200,"output_tokens":40}}"#,
                ])

                let snapshot = await LocalTokenUsageProvider(calendar: localCalendar, now: { reference })
                    .snapshot(home: home)

                XCTAssertEqual(snapshot.availability, .available)
                XCTAssertEqual(snapshot.today.totalTokens, 120, "UTC\(offset), \(timestamp)")
                XCTAssertEqual(snapshot.last7Days.totalTokens, 120)
            }
        }
    }

    /// 응답 ID별 소비량 병합·복사 충돌·날짜 배분 및 누계 과대값 제외 검증
    func testResponseUsageDeduplicatesCopiesAndOverridesCumulativeCounters() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeRollout(in: home, date: referenceDate, name: "rollout-parent.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"thread-a"}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-29T10:00:00Z","payload":{"thread_id":"thread-a","response_id":"resp-1","usage":{"input_tokens":10,"output_tokens":4,"input_tokens_details":{"cached_tokens":3}}}}"#,
            #"{"timestamp":"2026-08-29T10:01:00Z","type":"token_count","usage":{"input_tokens":1000,"output_tokens":100}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-30T10:00:00Z","payload":{"thread_id":"thread-a","response_id":"resp-2","usage":{"input_tokens":7,"output_tokens":2,"input_tokens_details":{"cached_tokens":2}}}}"#,
            #"{"timestamp":"2026-08-30T10:01:00Z","type":"token_count","usage":{"input_tokens":2000,"output_tokens":200}}"#,
        ])
        try writeRollout(in: home, date: referenceDate, name: "rollout-parent_ambiguous.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"thread-a","history_base":{"end_byte_offset":100}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-29T10:00:00Z","payload":{"thread_id":"thread-a","response_id":"resp-1","usage":{"input_tokens":12,"output_tokens":3,"input_tokens_details":{"cached_tokens":4}}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-30T10:00:00Z","payload":{"thread_id":"thread-a","response_id":"resp-2","usage":{"input_tokens":7,"output_tokens":2,"input_tokens_details":{"cached_tokens":2}}}}"#,
            #"{"timestamp":"2026-08-30T10:02:00Z","type":"token_count","usage":{"input_tokens":9000,"output_tokens":900}}"#,
        ])
        try writeRollout(in: home, date: referenceDate, name: "rollout-parent_nested.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"thread-a","history_base":{"end_byte_offset":50}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-30T10:00:00Z","payload":{"thread_id":"thread-a","response_id":"resp-2","usage":{"input_tokens":7,"output_tokens":2,"input_tokens_details":{"cached_tokens":2}}}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-30T10:03:00Z","payload":{"thread_id":"thread-a","response_id":"resp-3","usage":{"input_tokens":5,"output_tokens":1,"input_tokens_details":{"cached_tokens":1}}}}"#,
        ])

        let reference = referenceDate
        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)

        XCTAssertEqual(snapshot.availability, .available)
        XCTAssertEqual(snapshot.dailyPoints.dropLast().last?.totals,
            TokenUsageTotals(inputTokens: 12, outputTokens: 4, cachedInputTokens: 4))
        XCTAssertEqual(snapshot.today, TokenUsageTotals(inputTokens: 12, outputTokens: 3, cachedInputTokens: 3))
        XCTAssertEqual(snapshot.last7Days, TokenUsageTotals(inputTokens: 24, outputTokens: 7, cachedInputTokens: 7))
        XCTAssertEqual(snapshot.totalSessions, 1)
        XCTAssertEqual(snapshot.dailyPoints.last?.sessionCount, 1)
    }

    /// 계보 시드 제외·첫 응답 증가분·자식 스레드 분리 검증
    func testLineageFallbackExcludesInheritedSeedAndKeepsNewUsage() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeRollout(in: home, date: referenceDate, name: "rollout-child.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"child-a","parent_thread_id":"parent","history_base":{"end_byte_offset":100}}}"#,
            #"{"timestamp":"2026-08-28T10:00:00Z","type":"token_count","usage":{"input_tokens":100}}"#,
            #"{"timestamp":"2026-08-29T10:00:00Z","type":"token_count","usage":{"input_tokens":110},"last_token_usage":{"input_tokens":10}}"#,
            #"{"timestamp":"2026-08-30T10:00:00Z","type":"token_count","usage":{"input_tokens":130},"last_token_usage":{"input_tokens":20}}"#,
        ])
        try writeRollout(in: home, date: referenceDate, name: "rollout-child_early.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"child-b","parent_thread_id":"parent","history_base":{"end_byte_offset":120}}}"#,
            #"{"timestamp":"2026-08-29T11:00:00Z","type":"token_count","usage":{"input_tokens":110},"last_token_usage":{"input_tokens":10}}"#,
        ])
        try writeRollout(in: home, date: referenceDate, name: "rollout-child_inherited.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"child-c","parent_thread_id":"parent"}}"#,
            #"{"timestamp":"2026-08-30T12:00:00Z","type":"token_count","usage":{"input_tokens":100}}"#,
        ])

        let reference = referenceDate
        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)

        XCTAssertEqual(snapshot.dailyPoints.dropLast().last?.inputTokens, 20)
        XCTAssertEqual(snapshot.today.inputTokens, 20)
        XCTAssertEqual(snapshot.last7Days.inputTokens, 40)
        XCTAssertEqual(snapshot.totalSessions, 2)
    }

    /// 응답 ID 누락 시 누계 증가분만 사용하고 반복 last 사용량 제외 검증
    func testMissingResponseIdentityFallsBackToCumulativeDeltas() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeRollout(in: home, date: referenceDate, name: "legacy.jsonl", lines: [
            #"{"type":"session_meta","payload":{"id":"legacy-thread"}}"#,
            #"{"type":"token_usage_record","timestamp":"2026-08-30T10:00:00Z","payload":{"thread_id":"legacy-thread","usage":{"input_tokens":999,"output_tokens":999}}}"#,
            #"{"timestamp":"2026-08-30T10:01:00Z","type":"token_count","usage":{"input_tokens":10,"output_tokens":2},"last_token_usage":{"input_tokens":10,"output_tokens":2}}"#,
            #"{"timestamp":"2026-08-30T10:02:00Z","type":"token_count","usage":{"input_tokens":20,"output_tokens":4},"last_token_usage":{"input_tokens":10,"output_tokens":2}}"#,
            #"{"timestamp":"2026-08-30T10:03:00Z","type":"token_count","usage":{"input_tokens":20,"output_tokens":4},"last_token_usage":{"input_tokens":10,"output_tokens":2}}"#,
        ])

        let reference = referenceDate
        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)

        XCTAssertEqual(snapshot.today, TokenUsageTotals(inputTokens: 20, outputTokens: 4))
        XCTAssertEqual(snapshot.totalSessions, 1)
    }

    /// 캐시 미제공·실제 0·Boolean 입력 구분 검증
    @MainActor
    func testCachedInputDistinguishesUnavailableFromZeroAndRejectsBooleans() async throws {
        for (counter, expected) in [("", nil as Int64?), (",\"cached_input_tokens\":0", 0),
                                     (",\"cached_input_tokens\":true", nil), (",\"cached_input_tokens\":1", 1)] {
            let home = try makeHome()
            defer { try? FileManager.default.removeItem(at: home) }
            try writeRollout(in: home, date: referenceDate, name: "cache.jsonl", lines: [
                "{\"type\":\"token_count\",\"usage\":{\"input_tokens\":2,\"output_tokens\":1\(counter)}}",
            ])
            let reference = referenceDate
            let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)
            XCTAssertEqual(snapshot.today.cachedInputTokens, expected)
            XCTAssertEqual(snapshot.today.totalTokens, 3)
            let point = try XCTUnwrap(snapshot.dailyPoints.last)
            XCTAssertTrue(TokenContributionGrid.tooltip(for: point).contains("cache \(expected.map(String.init) ?? "—")"))
        }
    }

    func testProviderDeduplicatesCumulativeTokenCountsAndPreservesSplit() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try writeRollout(
            in: home,
            date: referenceDate,
            name: "rollout-today.jsonl",
            lines: [
                #"{"timestamp":"2026-08-30T10:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"output_tokens":4}}}}"#,
                #"{"timestamp":"2026-08-30T10:01:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25,"output_tokens":7}}}}"#,
                #"{"timestamp":"2026-08-30T10:02:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20,"output_tokens":6}}}}"#,
            ]
        )
        try writeRollout(
            in: home,
            date: date(offset: -1),
            name: "rollout-yesterday.jsonl",
            lines: [
                #"{"type":"token_count","usage":{"input_tokens":3,"output_tokens":2}}"#,
            ]
        )

        let reference = referenceDate
        let provider = LocalTokenUsageProvider(calendar: calendar, now: { reference })
        let snapshot = await provider.snapshot(home: home)

        XCTAssertEqual(snapshot.availability, .available)
        XCTAssertEqual(snapshot.dailyPoints.count, 168)
        XCTAssertEqual(snapshot.today.inputTokens, 25)
        XCTAssertEqual(snapshot.today.outputTokens, 7)
        XCTAssertEqual(snapshot.today.totalTokens, 32)
        XCTAssertEqual(snapshot.totalSessions, 2)
        XCTAssertEqual(snapshot.averageTokensPerSession, 18.5, accuracy: 0.000_001)
        XCTAssertEqual(snapshot.last7Days.inputTokens, 28)
        XCTAssertEqual(snapshot.last7Days.outputTokens, 9)
    }

    /// 자정·감소·중복 이벤트의 증가분 날짜 배분 및 세션 중복 방지
    func testProviderBucketsCumulativeDeltasAcrossMidnight() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeRollout(in: home, date: date(offset: -1), name: "midnight.jsonl", lines: [
            #"{"timestamp":"2026-08-29T23:58:00Z","type":"session_meta"}"#,
            #"{"timestamp":"2026-08-29T23:59:00Z","type":"token_count","usage":{"input_tokens":10,"output_tokens":4}}"#,
            #"{"timestamp":"2026-08-30T00:01:00Z","type":"token_count","usage":{"input_tokens":25,"output_tokens":7}}"#,
            #"{"timestamp":"2026-08-30T00:02:00Z","type":"token_count","usage":{"input_tokens":20,"output_tokens":6}}"#,
            #"{"timestamp":"2026-08-30T00:03:00Z","type":"token_count","usage":{"input_tokens":25,"output_tokens":7}}"#,
        ])
        let reference = referenceDate
        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)
        XCTAssertEqual(snapshot.today, TokenUsageTotals(inputTokens: 15, outputTokens: 3))
        XCTAssertEqual(snapshot.dailyPoints.dropLast().last?.totalTokens, 14)
        XCTAssertEqual(snapshot.last7Days.totalTokens, 32)
        XCTAssertEqual(snapshot.totalSessions, 1)
        XCTAssertEqual(snapshot.dailyPoints.last?.sessionCount, 1)
        XCTAssertEqual(snapshot.dailyPoints.dropLast().last?.sessionCount, 0)
    }

    /// 정수 0·1과 Boolean 구분 및 자정 누적량 배분
    func testProviderAcceptsZeroAndOneCountersAcrossMidnightAndSkipsBooleans() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeRollout(in: home, date: date(offset: -1), name: "small-counters.jsonl", lines: [
            #"{"timestamp":"2026-08-29T23:58:00Z","type":"token_count","usage":{"input_tokens":0,"output_tokens":0}}"#,
            #"{"timestamp":"2026-08-29T23:58:30Z","type":"token_count","usage":{"input_tokens":true,"output_tokens":true}}"#,
            #"{"timestamp":"2026-08-29T23:59:00Z","type":"token_count","usage":{"input_tokens":1,"output_tokens":0}}"#,
            #"{"timestamp":"2026-08-30T00:01:00Z","type":"token_count","usage":{"input_tokens":2,"output_tokens":1}}"#,
        ])
        try writeRollout(in: home, date: date(offset: 0), name: "booleans-only.jsonl", lines: [
            #"{"timestamp":"2026-08-30T00:02:00Z","type":"token_count","usage":{"input_tokens":true,"output_tokens":false}}"#,
        ])

        let reference = referenceDate
        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)

        XCTAssertEqual(snapshot.dailyPoints.dropLast().last?.totals, TokenUsageTotals(inputTokens: 1, outputTokens: 0))
        XCTAssertEqual(snapshot.today, TokenUsageTotals(inputTokens: 1, outputTokens: 1))
        XCTAssertEqual(snapshot.last7Days.totalTokens, 3)
        XCTAssertEqual(snapshot.totalSessions, 1)
        XCTAssertEqual(snapshot.dailyPoints.last?.sessionCount, 1)
    }

    /// 숫자 epoch 0·1과 Boolean 시각의 구분 및 fallback 보존
    func testProviderDistinguishesSmallNumericTimestampsFromBooleans() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let reference = calendar.date(from: DateComponents(year: 1970, month: 1, day: 2, hour: 12))!
        try writeRollout(in: home, date: Date(timeIntervalSince1970: 0), name: "timestamps.jsonl", lines: [
            #"{"timestamp":0,"created_at":"1969-12-31T23:59:59Z","type":"token_count","usage":{"input_tokens":1}}"#,
            #"{"timestamp":1,"created_at":"1969-12-31T23:59:59Z","type":"token_count","usage":{"input_tokens":2}}"#,
            #"{"timestamp":true,"created_at":"1970-01-02T00:01:00Z","type":"token_count","usage":{"input_tokens":3}}"#,
        ])

        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)

        XCTAssertEqual(snapshot.dailyPoints.suffix(3).map(\.totalTokens), [0, 2, 1])
        XCTAssertEqual(snapshot.today.inputTokens, 1)
        XCTAssertEqual(snapshot.totalSessions, 1)
    }

    /// 168일보다 오래된 디렉터리의 재개 세션에서 최근 증가분만 집계
    func testProviderIncludesResumedOldRollout() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeRollout(in: home, date: date(offset: -200), name: "resumed.jsonl", lines: [
            #"{"timestamp":"2026-02-11T10:00:00Z","type":"token_count","usage":{"input_tokens":100,"output_tokens":20}}"#,
            #"{"timestamp":"2026-08-30T10:00:00Z","type":"token_count","usage":{"input_tokens":125,"output_tokens":25}}"#,
        ])
        let reference = referenceDate
        let snapshot = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)
        XCTAssertEqual(snapshot.today.totalTokens, 30)
        XCTAssertEqual(snapshot.last30Days.totalTokens, 30)
        XCTAssertEqual(snapshot.totalSessions, 1)
    }

    /// 읽기 불가 파일의 정상 0 사용량 오인 방지
    func testUnreadableRolloutReportsFailure() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("sessions/locked.jsonl")
        try Data(#"{"type":"token_count","usage":{"input_tokens":10}}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let reference = referenceDate
        let result = await LocalTokenUsageProvider(calendar: calendar, now: { reference }).snapshot(home: home)
        XCTAssertEqual(result.availability, .unavailable)
        XCTAssertEqual(result.error, .rolloutReadFailed)
    }

    /// 168일의 양 끝 날짜 포함과 오늘·7일·30일 요약 범위 유지 검증
    func testAggregatorZeroFills168DaysAndUsesInclusiveRangeBoundaries() {
        let aggregator = TokenUsageAggregator(calendar: calendar)
        let sessions = [
            TokenUsageSessionUsage(date: referenceDate, inputTokens: 10, outputTokens: 1),
            TokenUsageSessionUsage(date: date(offset: -6), inputTokens: 20, outputTokens: 2),
            TokenUsageSessionUsage(date: date(offset: -7), inputTokens: 30, outputTokens: 3),
            TokenUsageSessionUsage(date: date(offset: -29), inputTokens: 40, outputTokens: 4),
            TokenUsageSessionUsage(date: date(offset: -30), inputTokens: 50, outputTokens: 5),
            TokenUsageSessionUsage(date: date(offset: -84), inputTokens: 60, outputTokens: 6),
            TokenUsageSessionUsage(date: date(offset: -167), inputTokens: 70, outputTokens: 7),
            TokenUsageSessionUsage(date: date(offset: -168), inputTokens: 80, outputTokens: 8),
            TokenUsageSessionUsage(date: date(offset: 1), inputTokens: 70, outputTokens: 7),
        ]

        let snapshot = aggregator.aggregate(sessions: sessions, generatedAt: referenceDate)
        let today = calendar.startOfDay(for: referenceDate)
        let first = calendar.date(byAdding: .day, value: -167, to: today)!

        XCTAssertEqual(snapshot.dailyPoints.count, 168)
        XCTAssertEqual(snapshot.dailyPoints.first?.date, first)
        XCTAssertEqual(snapshot.dailyPoints.last?.date, today)
        XCTAssertEqual(snapshot.today.totalTokens, 11)
        XCTAssertEqual(snapshot.last7Days.totalTokens, 33)
        XCTAssertEqual(snapshot.last30Days.totalTokens, 110)
        // 최근 30일 밖의 과거 기록도 168일 전체 세션 집계에 포함
        XCTAssertEqual(snapshot.totalSessions, 7)
        XCTAssertEqual(snapshot.averageTokensPerSession, 44, accuracy: 0.000_001)

        let nonZero = snapshot.dailyPoints.filter { $0.totalTokens > 0 }
        XCTAssertEqual(nonZero.count, 7)
        XCTAssertEqual(nonZero.map(\.sessionCount), [1, 1, 1, 1, 1, 1, 1])
    }

    func testMalformedAndContentBearingLinesDoNotBecomeUsage() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try writeRollout(
            in: home,
            date: referenceDate,
            name: "content-only.jsonl",
            lines: [
                #"{"timestamp":"2026-08-30T11:00:00Z","type":"message","message":{"usage":{"input_tokens":999,"output_tokens":999},"content":"do not retain"}}"#,
                "not json and intentionally malformed",
            ]
        )
        try writeRollout(
            in: home,
            date: referenceDate,
            name: "valid-token-shape.jsonl",
            lines: [
                #"{"timestamp":"2026-08-30T12:00:00Z","type":"event_msg","payload":{"type":"message","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":1000}},"content":"ignore"}}"#,
            ]
        )

        let reference = referenceDate
        let provider = LocalTokenUsageProvider(calendar: calendar, now: { reference })
        let snapshot = await provider.snapshot(home: home)

        XCTAssertEqual(snapshot.today, .zero)
        XCTAssertEqual(snapshot.totalSessions, 0)
        XCTAssertEqual(snapshot.averageTokensPerSession, 0)
    }

    func testNegativeAndOverflowCountersAreClampedSafely() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }

        try writeRollout(
            in: home,
            date: referenceDate,
            name: "overflow.jsonl",
            lines: [
                #"{"timestamp":"2026-08-30T13:00:00Z","type":"token_count","usage":{"input_tokens":-12,"output_tokens":999999999999999999999999999999}}"#,
            ]
        )

        let reference = referenceDate
        let provider = LocalTokenUsageProvider(calendar: calendar, now: { reference })
        let snapshot = await provider.snapshot(home: home)

        XCTAssertEqual(snapshot.today.inputTokens, 0)
        XCTAssertEqual(snapshot.today.outputTokens, Int64.max)
        XCTAssertEqual(snapshot.today.totalTokens, Int64.max)
        XCTAssertEqual(snapshot.totalSessions, 1)
        XCTAssertEqual(TokenUsageTotals(inputTokens: -1, outputTokens: -2), .zero)
    }

    func testMissingSessionsDirectoryIsAvailableEmptyWithZeroFill() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenUsageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let reference = referenceDate
        let provider = LocalTokenUsageProvider(calendar: calendar, now: { reference })
        let snapshot = await provider.snapshot(home: home)

        XCTAssertEqual(snapshot.availability, .available)
        XCTAssertEqual(snapshot.dailyPoints.count, 168)
        XCTAssertTrue(snapshot.dailyPoints.allSatisfy { $0 == TokenUsageDailyPoint(date: $0.date) })
        XCTAssertEqual(snapshot.totalSessions, 0)
        XCTAssertEqual(snapshot.averageTokensPerSession, 0)
    }

    /// 단일 토큰 요약 스냅샷 생성
    private func usageSnapshot(
        inputTokens: Int64,
        outputTokens: Int64,
        cachedInputTokens: Int64? = nil,
        availability: TokenUsageAvailability = .available
    ) -> TokenUsageSnapshot {
        let totals = TokenUsageTotals(inputTokens: inputTokens, outputTokens: outputTokens, cachedInputTokens: cachedInputTokens)
        return TokenUsageSnapshot(
            generatedAt: referenceDate,
            dailyPoints: [TokenUsageDailyPoint(
                date: referenceDate,
                totals: totals,
                sessionCount: totals.totalTokens == 0 ? 0 : 1
            )],
            today: totals,
            last7Days: totals,
            last30Days: totals,
            totalSessions: totals.totalTokens == 0 ? 0 : 1,
            averageTokensPerSession: totals.totalTokens == 0 ? 0 : Double(totals.totalTokens),
            availability: availability,
            error: availability == .unavailable ? .sessionsDirectoryUnavailable : nil
        )
    }

    /// 테스트 전용 SQLite 디렉터리 생성
    private func makePersistenceDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenUsagePersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenUsageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("sessions", isDirectory: true),
            withIntermediateDirectories: true
        )
        return home
    }

    private func writeRollout(
        in home: URL,
        date: Date,
        name: String,
        lines: [String]
    ) throws {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let sessions = home.appendingPathComponent("sessions", isDirectory: true)
        let directory = sessions
            .appendingPathComponent(String(format: "%04d", components.year ?? 0), isDirectory: true)
            .appendingPathComponent(String(format: "%02d", components.month ?? 0), isDirectory: true)
            .appendingPathComponent(String(format: "%02d", components.day ?? 0), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = Data(lines.joined(separator: "\n").utf8)
        try data.write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    private func date(offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: referenceDate)!
    }
}
