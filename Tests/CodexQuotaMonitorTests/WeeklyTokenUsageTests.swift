@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import QuotaFeatures
@testable import QuotaUI
// 목적: 일별 집계 장기 보관·보관 기간·주간 차트·설정 호환 검증
// 이용처: 주간 토큰 사용량 기능 회귀 테스트
// 사용방법: swift test --filter WeeklyTokenUsageTests
import AppKit
import Foundation
import SQLite3
import SwiftUI
import XCTest

/// 실제 사용자 데이터와 분리된 장기 집계·주간 화면 검증
@MainActor
final class WeeklyTokenUsageTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    /// 윤년의 1년 포함 경계 367일 및 월말 보정 검증
    func testLeapYearAndCalendarMonthBoundaries() {
        let value = TokenUsageOptions()
        let now = date(2025, 1, 1)
        XCTAssertEqual(value.cutoff(at: now, calendar: calendar), date(2024, 1, 1))
        XCTAssertEqual(TokenUsageOptions(retentionMonths: 3).cutoff(at: date(2024, 5, 31), calendar: calendar), date(2024, 2, 29))
        let count = calendar.dateComponents([.day], from: value.cutoff(at: now, calendar: calendar), to: now).day! + 1
        XCTAssertEqual(count, TokenUsageOptions.maximumHistoryDays)
    }

    /// 연도 경계를 넘는 월~일 구성과 미래 날짜·누계 구분 검증
    func testWeekCrossesYearAndExcludesFutureDays() {
        let now = date(2026, 1, 1)
        let source = snapshot([point(date(2025, 12, 29), 10), point(now, 20)], now: now)
        let week = TokenUsageWeek(snapshot: source, now: now, calendar: calendar)
        XCTAssertEqual(week.start, date(2025, 12, 29))
        XCTAssertEqual(week.end, date(2026, 1, 5))
        XCTAssertEqual(week.days.count, 7)
        XCTAssertEqual(week.total.inputTokens, 30)
        XCTAssertEqual(week.days.filter(\.isFuture).count, 3)
        XCTAssertTrue(week.days.filter(\.isFuture).allSatisfy { $0.point == nil })
    }

    /// 보관되지 않은 날짜와 실제 0 사용량의 구분 및 주간 탐색 제한 검증
    func testMissingDaysAreNotShownAsRecordedZerosAndNavigationClamps() {
        let now = date(2026, 10, 23)
        let source = TokenUsageSnapshot(generatedAt: now,
            dailyPoints: [point(date(2026, 10, 22), 0), point(now, 10)], recordedDates: [now])
        let week = TokenUsageWeek(snapshot: source, now: now, calendar: calendar)
        XCTAssertNil(week.days.first { $0.date == date(2026, 10, 22) }?.point)
        XCTAssertNotNil(week.days.first { $0.date == now }?.point)
        let first = TokenUsageWeek(snapshot: source, now: now, weekOffset: -200, retentionMonths: 3, calendar: calendar)
        XCTAssertFalse(first.canGoBack)
        XCTAssertTrue(first.canGoForward)
        let future = TokenUsageWeek(snapshot: source, now: now, weekOffset: 20, calendar: calendar)
        XCTAssertEqual(future.offset, 0)
    }

    /// 누락 설정 기본값·사용자 선택 재시작 복원 검증
    func testOptionsCompatibilityAndPersistence() throws {
        XCTAssertEqual(try JSONDecoder().decode(TokenUsageOptions.self, from: Data("{}".utf8)), TokenUsageOptions())
        let suite = "WeeklyTokenUsageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PreferencesStore(userDefaults: defaults)
        XCTAssertFalse(store.tokenUsageOptions.weeklyChartEnabled)
        let options = TokenUsageOptions(weeklyChartEnabled: true, chartStyle: .line, retentionMonths: 6)
        store.updateTokenUsageOptions(options)
        XCTAssertEqual(PreferencesStore(userDefaults: defaults).tokenUsageOptions, options)
    }

    /// 설정 파일 저장 실패 시 표시·보관 정책의 부분 변경 차단 검증
    func testOptionsRollbackWhenSettingsWriteFails() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "WeeklyTokenUsageTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        let store = PreferencesStore(userDefaults: defaults, configurationFile: file)
        try Data("invalid".utf8).write(to: file.fileURL)
        store.updateTokenUsageOptions(.init(weeklyChartEnabled: true, chartStyle: .line, retentionMonths: 3))
        XCTAssertEqual(store.tokenUsageOptions, TokenUsageOptions())
        XCTAssertNotNil(store.persistenceError)
    }

    /// 월 길이가 바뀌어도 메모리 캐시에서 보관 경계를 지난 날짜가 제거되는지 검증
    func testMemorySnapshotRollsCalendarRetentionBoundary() {
        let sourceDate = date(2026, 10, 23)
        let old = date(2026, 7, 31)
        let boundary = date(2026, 8, 1)
        let source = snapshot([point(old, 10), point(boundary, 20)], now: sourceDate)
        let retained = source.retained(months: 3, at: date(2026, 11, 1), calendar: calendar)
        XCTAssertEqual(retained.generatedAt, sourceDate)
        XCTAssertNil(retained.dailyPoints.first { $0.date == old })
        XCTAssertEqual(retained.dailyPoints.first { $0.date == boundary }?.inputTokens, 20)
    }

    /// 실제 막대·선·미로드 화면의 네이티브 렌더 검증
    func testChartStylesAndEmptyStateRender() throws {
        let now = date(2026, 10, 23)
        let source = snapshot((0..<7).map { point(calendar.date(byAdding: .day, value: -$0, to: now)!, Int64(($0 + 1) * 10000)) }, now: now)
        for style in TokenChartStyle.allCases {
            let renderer = ImageRenderer(content: WeeklyTokenUsageChart(snapshot: source,
                options: .init(weeklyChartEnabled: true, chartStyle: style), now: now, calendar: calendar)
                .padding(16).frame(width: 608).background(Color.black).environment(\.colorScheme, .dark))
            renderer.scale = 1
            let image = try XCTUnwrap(renderer.cgImage)
            XCTAssertEqual(image.width, 608)
            XCTAssertGreaterThan(image.height, 200)
        }
        let empty = ImageRenderer(content: WeeklyTokenUsageChart(snapshot: nil, options: .init()).frame(width: 608))
        XCTAssertNotNil(empty.cgImage)
    }

    /// 고정 UTC 날짜의 테스트 값 구성
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    /// 캐시의 중복 합산이 없는 일별 카운터 구성
    private func point(_ day: Date, _ input: Int64) -> TokenUsageDailyPoint {
        TokenUsageDailyPoint(date: day, inputTokens: input, outputTokens: 0, cachedInputTokens: input / 2, sessionCount: input > 0 ? 1 : 0)
    }

    /// 1년 수집 데이터를 사용한 기존 스냅샷 경계 생성
    private func snapshot(_ points: [TokenUsageDailyPoint], now: Date) -> TokenUsageSnapshot {
        TokenUsageAggregator(calendar: calendar, dayCount: TokenUsageOptions.maximumHistoryDays).aggregate(dailyPoints: points, generatedAt: now)
    }

    /// 사용자 인증·기록을 참조하지 않는 격리 폴더 생성
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

/// 정상 고정 집계를 반환하는 로컬 기록 읽기 대역
