@testable import ProviderClaude
// 목적: 공식 /usage 응답·제한·시간대 및 실계정 신규 조회 검증
// 이용처: Claude 수동·주기 새로고침
// 사용방법: swift test --filter ClaudeUsageQueryTests
// 실행 예시: CLAUDE_QUERY_LIVE_HOME=~/.claude swift test --filter ClaudeUsageQueryTests
import Foundation
import XCTest

/// 텍스트 응답의 방어적 파싱과 실제 조회 검증
final class ClaudeUsageQueryTests: XCTestCase {
    func testUsageWithElapsedTimeAndDayProgress() throws {
        let now = Date(timeIntervalSince1970: 1793152800)
        let text = """
        Current session: 13% used · 1h 20m of 5h · resets Oct 28 at 3:10pm (Asia/Seoul)
        Current week (all models): 2% used · day 3 of 7 · resets Oct 31 at 7pm (Asia/Seoul)
        Current week (Fable): 9.5% used · day 3 of 7 · resets Oct 31 at 7pm (Asia/Seoul)

        What's contributing to your usage?
        Last 5h · 12 requests · 2 sessions
        """
        let rates = try ClaudeUsageQuery.decode(text: text, now: now)
        XCTAssertEqual(rates.count, 3)
        XCTAssertEqual(rates["five_hour"]?["used_percentage"], 13)
        XCTAssertEqual(rates["five_hour"]?["resets_at"], 1793167800)
        XCTAssertEqual(rates["seven_day"]?["used_percentage"], 2)
        XCTAssertEqual(rates["seven_day"]?["resets_at"], 1793440800)
        XCTAssertEqual(rates["model:Fable"]?["used_percentage"], 9.5)
    }

    func testProgressIsOptionalAndCannotConsumeAnotherLine() throws {
        let now = Date(timeIntervalSince1970: 1793152800)
        func parse(_ progress: String) throws -> Double? {
            let text = "Current session: 4% used · \(progress)resets Oct 28 at 3:10pm (Asia/Seoul)"
            return try ClaudeUsageQuery.decode(text: text, now: now)["five_hour"]?["used_percentage"]
        }
        for progress in ["", "<1m of 5h · ", "30m of 5h · ", "1h of 5h • ", "2h 5m of 5h - "] {
            XCTAssertEqual(try parse(progress), 4, progress)
        }
        for invalid in ["unknown · ", "2h of 5h ·\n", "1h of 5h · 2h of 5h · "] {
            XCTAssertThrowsError(try parse(invalid), invalid)
        }
    }

    /// 5시간·주간 구간과 시차·분 생략 표시의 독립 변환 검증
    func testOfficialTextAndResetTimeZones() throws {
        let now = Date(timeIntervalSince1970: 1793152800)
        let text = "Current session: 13% used · resets Oct 28 at 3:10pm (Asia/Seoul)\nCurrent week (all models): 2% used · resets Oct 31 at 7pm (Asia/Seoul)"
        let rates = try ClaudeUsageQuery.decode(text: text, now: now)
        XCTAssertEqual(rates["five_hour"]?["used_percentage"], 13)
        XCTAssertEqual(rates["five_hour"]?["resets_at"], 1793167800)
        XCTAssertEqual(rates["seven_day"]?["resets_at"], 1793440800)
        XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: "Showing last-known usage\n" + text, now: now))
        for note in ["Usage as of 10:00am", "Usage AS OF yesterday", "Showing last known usage"] {
            XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: note + "\n" + text, now: now)) {
                XCTAssertEqual($0 as? ClaudeQuotaError, .staleUsage)
            }
        }
        XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: "Usage endpoint is rate limited", now: now))
        XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: "unexpected format", now: now)) {
            XCTAssertEqual($0 as? ClaudeQuotaError, .unrecognizedUsage)
            XCTAssertFalse($0.localizedDescription.contains("unexpected format"))
        }
    }

    /// 만료된 5시간 구간의 독립 제외와 유효 주간 구간 보존 검증
    func testExpiredWindowDoesNotDiscardValidWeeklyUsage() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-31T08:50:02Z"))
        for reset in ["Oct 31 at 5:50pm", "5:50pm"] {
            let text = "Current session: 42% used · resets \(reset) (Asia/Seoul)\nCurrent week (all models): 13% used · resets Oct 31 at 7pm (Asia/Seoul)"
            let rates = try ClaudeUsageQuery.decode(text: text, now: now)
            XCTAssertNil(rates["five_hour"])
            XCTAssertEqual(rates["seven_day"]?["used_percentage"], 13)
        }
        XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: "Current session: 42% used · resets Oct 31 at 5:50pm (Asia/Seoul)", now: now)) {
            XCTAssertEqual($0 as? ClaudeQuotaError, .staleUsage)
        }
    }

    /// 연말의 다음 해 초기화 시각과 잘못된 시각의 구분 검증
    func testYearBoundaryAndMalformedResetRemainDistinct() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T14:00:00Z"))
        let text = "Current session: 1% used · resets Jan 1 at 1am (Asia/Seoul)"
        XCTAssertNotNil(try ClaudeUsageQuery.decode(text: text, now: now)["five_hour"])
        XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: "Current session: 1% used · resets invalid (Asia/Seoul)", now: now))
    }

    /// 다음 해 시각의 연도 표기와 쉼표 구분 표기에서 5시간·주간 구간 유지 검증
    func testYearQualifiedAndCommaSeparatedResetFormats() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T14:00:00Z"))
        let expectedSession = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-31T16:20:00Z")).timeIntervalSince1970
        let expectedWeek = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-05T10:00:00Z")).timeIntervalSince1970
        for (session, week) in [("Jan 1, 2027 at 1:20am", "Jan 5, 2027 at 7pm"),
                                ("Jan 1, 2027, 1:20am", "Jan 5, 2027, 7pm"),
                                ("Jan 1, 1:20am", "Jan 5, 7pm")] {
            let text = "Current session: 4% used · resets \(session) (Asia/Seoul)\nCurrent week (all models): 9% used · resets \(week) (Asia/Seoul)"
            let rates = try ClaudeUsageQuery.decode(text: text, now: now)
            XCTAssertEqual(rates["five_hour"]?["resets_at"], expectedSession, session)
            XCTAssertEqual(rates["seven_day"]?["resets_at"], expectedWeek, week)
        }
    }

    /// 시작 전 5시간 구간의 초기화 미표기 행과 주간 구간의 독립 처리 검증
    func testSessionLineWithoutResetKeepsWeeklyUsage() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-30T10:21:00Z"))
        let text = "Current session: 0% used\nCurrent week (all models): 0% used · resets Dec 5 at 7pm (Asia/Seoul)"
        let rates = try ClaudeUsageQuery.decode(text: text, now: now)
        XCTAssertEqual(rates["five_hour"], ["used_percentage": 0])
        XCTAssertNotNil(rates["seven_day"])
    }

    func testUndatedRowsRequireCompleteStandardLines() throws {
        let now = Date()
        let rates = try ClaudeUsageQuery.decode(text: "Current session: 12.5% used\nCurrent week (all models): 100% used", now: now)
        XCTAssertEqual(rates["five_hour"], ["used_percentage": 12.5])
        XCTAssertEqual(rates["seven_day"], ["used_percentage": 100])
        for line in ["Current session: 101% used", "Current session: 10% used · resets",
                     "Current session: 2% used · 1h of 5h ·", "Current week (Fable): 2% used",
                     "Current session: 10% used\nCurrent session: 20% used", "Last-known\nCurrent session: 10% used"] {
            XCTAssertThrowsError(try ClaudeUsageQuery.decode(text: line, now: now))
        }
    }

    /// 명시한 실제 폴더에서 새 조회 시각과 서버 비율 수신 검증
    func testRealOfficialUsageWhenConfigured() async throws {
        guard let path = ProcessInfo.processInfo.environment["CLAUDE_QUERY_LIVE_HOME"] else { throw XCTSkip("실계정 조회 폴더 미지정") }
        let home = URL(fileURLWithPath: path), start = Date()
        let snapshot = try await ClaudeUsageQuery().refresh(home: home, cli: ClaudeCLI())
        for key in ["five_hour", "seven_day"] {
            let resetWindow = snapshot.windows[key]
            let undated = snapshot.undatedWindows[key]
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(resetWindow?.observedAt ?? undated?.observedAt), start)
            XCTAssertNotNil(resetWindow?.usedPercentage ?? undated?.usedPercentage)
        }
    }
}
