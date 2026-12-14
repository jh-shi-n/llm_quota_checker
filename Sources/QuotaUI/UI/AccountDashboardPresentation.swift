import QuotaCore
import QuotaFeatures
import Foundation

/// The callback contracts used by the account dashboard.  The closures are
/// deliberately account-state based so a panel can never accidentally read a
/// sibling account's home or usage data.
enum AccountDashboardPresentation {
    /// - 목적: 계정 상세에 표시할 최신 한도 스냅샷 선택
    /// - 우선순위: 동일 계정의 성공한 Ping 갱신 결과 중 더 최신 `lastUpdated`
    /// - 동률·시각 누락: 현재 전달된 계정 스냅샷 유지
    static func accountForDisplay(
        current: AccountSnapshot,
        probe: UsageWindowProbePresentationResult?
    ) -> AccountSnapshot {
        guard current.status != .offline, let probe,
              probe.isCurrentAccount,
              probe.result.accountID == current.id,
              probe.result.isSuccess,
              probe.quotaRefreshSucceeded == true,
              let refreshedAccount = probe.refreshedAccount,
              refreshedAccount.id == current.id,
              refreshedAccount.configurationGeneration == current.configurationGeneration,
              refreshedAccount.email == current.email,
              refreshedAccount.planType == current.planType,
              current.primaryResetSegmentID.map({ $0 == refreshedAccount.primaryResetSegmentID }) ?? true,
              current.secondaryResetSegmentID.map({ $0 == refreshedAccount.secondaryResetSegmentID }) ?? true,
              let currentUpdatedAt = current.lastUpdated,
              let refreshedUpdatedAt = refreshedAccount.lastUpdated,
              refreshedUpdatedAt > currentUpdatedAt
        else { return current }

        return refreshedAccount
    }
}

/// Pure formatting and semantic helpers shared by the dashboard and focused
/// presentation tests.  They never access account files or invoke a service.
public enum AccountDashboardFormatting {
    /// Claude 공식 예정 시각과 Codex 고정 관측 시각의 구분 표시
    public static func observedResetDate(
        _ resetAt: Date?, observation: ResetTimeObservation,
        status: AccountStatus, now: Date = Date(), provider: AccountProvider = .codex
    ) -> Date? {
        guard [.normal, .loading, .offline].contains(status), provider.capabilities.resetClock == .fixed || observation == .stableObserved,
              let resetAt, resetAt.timeIntervalSince1970.isFinite, resetAt > now else { return nil }
        return resetAt
    }

    /// 미확인·변동·만료·실패 상태의 일정 확정 오인 방지 문구
    public static func resetScheduleStatusText(
        _ resetAt: Date?, observation: ResetTimeObservation,
        status: AccountStatus, now: Date = Date(), provider: AccountProvider = .codex
    ) -> String {
        if status == .offline { return "오프라인 · 마지막 조회 기준" }
        guard [.normal, .loading].contains(status) else { return "재조회 필요 (이외)" }
        guard let resetAt, resetAt.timeIntervalSince1970.isFinite else { return "미확인" }
        guard resetAt > now else { return "재조회 필요 (초기화 시각 초과)" }
        if provider.capabilities.resetClock == .fixed {
            return status == .loading ? "조회 중" : "고정됨"
        }
        switch observation {
        case .stableObserved: return "고정됨"
        case .movingObserved: return "변동 중"
        case .checking: return "조회 중"
        }
    }

    /// 평균의 반올림과 Int64 상한 적용; 비정상·음수 입력은 0으로 정규화
    static func roundedTokenAverage(_ average: Double) -> Int64 {
        guard average.isFinite, average > 0 else { return 0 }
        let rounded = average.rounded()
        return rounded >= Double(Int64.max) ? Int64.max : Int64(rounded)
    }

    /// 현재 할당량 제목 옆의 5시간 한도 안내; 이동·실패·만료·7일 한도 제외
    public static func fiveHourResetNotice(for account: AccountSnapshot, now: Date = Date()) -> String? {
        guard account.status != .offline, account.primaryWindowMinutes == nil || account.primaryWindowMinutes == 300,
              let reset = observedResetDate(account.primaryResetAt,
            observation: account.primaryResetObservation, status: account.status, now: now, provider: account.provider) else { return nil }
        let remaining = remainingTimeText(until: reset, now: now)
        return "\(remaining) 뒤 5시간 할당량이 초기화될 예정입니다."
    }

    /// 서버 구간 길이에 따른 한도 제목과 구버전 기본 제목 반환
    public static func quotaWindowTitle(minutes: Double?, primary: Bool) -> String {
        guard let minutes else { return primary ? "5시간 할당량" : "주간 할당량" }
        guard minutes.isFinite, minutes > 0, minutes <= Double(Int32.max) else { return "한도 구간 확인 필요" }
        if minutes == 10080 { return "주간 할당량" }
        if minutes.truncatingRemainder(dividingBy: 1440) == 0 { return "\(numberText(Int64(minutes / 1440)))일 할당량" }
        if minutes.truncatingRemainder(dividingBy: 60) == 0 { return "\(numberText(Int64(minutes / 60)))시간 할당량" }
        return "\(numberText(Int64(min(minutes, Double(Int32.max)))))분 할당량"
    }

    /// 10일 이내 만료되는 Claude 로그인에 대한 재로그인 안내
    public static func loginExpirationNotice(for account: AccountSnapshot, now: Date = Date()) -> String? {
        guard account.provider.capabilities.loginExpiry, let expiration = account.loginExpiresAt,
              expiration.timeIntervalSince1970.isFinite,
              expiration.timeIntervalSince(now) <= 10 * 86400 else { return nil }
        guard expiration > now else { return "로그인이 만료되었습니다. 다시 로그인해 주세요." }
        return "로그인 만료 예정: \(dateText(expiration)) · 만료 전에 다시 로그인해 주세요."
    }

    public static func numberText(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// 만·백만·천만·억 단위의 소수 첫째 자리 축약 및 반올림 경계의 단위 승격
    public static func tokenCountText(_ value: Int64) -> String {
        guard value.magnitude >= 10_000 else { return numberText(value) }
        let units: [(divisor: Int64, suffix: String)] = [
            (10_000, "만"), (1_000_000, "백만"), (10_000_000, "천만"), (100_000_000, "억")
        ]
        var index = units.lastIndex { value.magnitude >= UInt64($0.divisor) } ?? 0
        var scaled = Decimal(value) / Decimal(units[index].divisor)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 1, .bankers)
        if index + 1 < units.count,
           abs(rounded) >= Decimal(units[index + 1].divisor) / Decimal(units[index].divisor) {
            index += 1
            scaled = Decimal(value) / Decimal(units[index].divisor)
            NSDecimalRound(&rounded, &scaled, 1, .bankers)
        }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 1
        return (formatter.string(from: NSDecimalNumber(decimal: rounded)) ?? String(value)) + units[index].suffix
    }

    public static func abbreviatedNumber(_ value: Int64) -> String {
        let sign = value < 0 ? "-" : ""
        let magnitude = Double(value.magnitude)
        let (scaled, suffix): (Double, String) = {
            switch magnitude {
            case 1_000_000_000...:
                return (magnitude / 1_000_000_000, "B")
            case 1_000_000...:
                return (magnitude / 1_000_000, "M")
            case 1_000...:
                return (magnitude / 1_000, "K")
            default:
                return (magnitude, "")
            }
        }()

        guard !suffix.isEmpty else { return "\(sign)\(numberText(value))" }
        let rounded: String
        if scaled >= 100 || scaled.rounded() == scaled {
            rounded = String(format: "%.0f", scaled)
        } else {
            var trimmed = String(format: "%.1f", scaled)
            while trimmed.last == "0" { trimmed.removeLast() }
            if trimmed.last == "." { trimmed.removeLast() }
            rounded = trimmed
        }
        return "\(sign)\(rounded)\(suffix)"
    }

    public static func dateText(
        _ date: Date?,
        dateStyle: DateFormatter.Style = .medium,
        timeStyle: DateFormatter.Style = .short
    ) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateStyle = dateStyle
        formatter.timeStyle = timeStyle
        return formatter.string(from: date)
    }

    public static func remainingTimeText(
        until date: Date?,
        now: Date = Date()
    ) -> String {
        guard let date else { return "—" }
        let seconds = Int((date.timeIntervalSince(now)).rounded())
        guard seconds > 0 else { return "곧 초기화" }
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)시간 \(minutes)분" : "\(hours)시간"
        }
        return "\(max(1, minutes))분"
    }

    /// Presents reset observation as `before → after (▼N분)` or
    /// `before → after (▲N분)`.  A missing side is kept explicit rather than
    /// implying that the probe changed the reset schedule.
    public static func resetDeltaText(
        before: Date?,
        after: Date?,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        guard let before, let after else {
            if let after { return dateText(after, dateStyle: .none, timeStyle: .short) }
            if let before { return dateText(before, dateStyle: .none, timeStyle: .short) }
            return "—"
        }

        let beforeText = dateText(before, dateStyle: .none, timeStyle: .short)
        let afterText = dateText(after, dateStyle: .none, timeStyle: .short)
        let minutes = Int((after.timeIntervalSince(before) / 60).rounded())
        guard minutes != 0 else { return "\(beforeText) → \(afterText)" }
        let arrow = minutes < 0 ? "▼" : "▲"
        let unit = "분"
        _ = calendar
        return "\(beforeText) → \(afterText) (\(arrow)\(abs(minutes))\(unit))"
    }

    /// 한도 조회 실패와 Reset 관찰값을 구분하는 날짜 표시
    public static func resetObservationText(
        before: Date?,
        after: Date?,
        quotaRefreshSucceeded: Bool?
    ) -> String {
        if quotaRefreshSucceeded == false {
            guard let before else { return "한도 조회 실패" }
            let priorDate = dateText(before, dateStyle: .medium, timeStyle: .short)
            return "기존 \(priorDate) · 한도 조회 실패"
        }

        guard let after else {
            guard let before else { return "—" }
            let priorDate = dateText(before, dateStyle: .medium, timeStyle: .short)
            return quotaRefreshSucceeded == true
                ? "조회 후 Reset 없음 · 이전 \(priorDate)"
                : "이전 \(priorDate)"
        }

        let afterText = dateText(after, dateStyle: .medium, timeStyle: .short)
        guard let before else { return afterText }
        let beforeText = dateText(before, dateStyle: .medium, timeStyle: .short)
        let minutes = Int((after.timeIntervalSince(before) / 60).rounded())
        guard minutes != 0 else { return "\(beforeText) → \(afterText)" }
        let arrow = minutes < 0 ? "▼" : "▲"
        return "\(beforeText) → \(afterText) (\(arrow)\(abs(minutes))분)"
    }
}

public enum AccountDashboardDefaults {
    /// 계정 파일 접근 없이 로컬 집계와 동일한 168일 기본 스냅샷 제공
    public static func unavailableTokenUsageSnapshot(
        generatedAt: Date = Date()
    ) -> TokenUsageSnapshot {
        TokenUsageAggregator().emptySnapshot(
            generatedAt: generatedAt,
            availability: .unavailable,
            error: .invalidHome
        )
    }

    /// A cache miss is intentionally distinct from an unavailable scan. It
    /// lets the dashboard render its empty state until Update is requested.
    public static let emptyTokenUsageLookup: TokenUsageSnapshotLookup = { _ in nil }

    /// Safe fallback for hosts that do not install the app's explicit update
    /// closure. It never scans a home or claims that usage was read.
    public static let unavailableTokenUsageRefresh: TokenUsageSnapshotRefresh = { _ in
        unavailableTokenUsageSnapshot()
    }

    public static func probePreflightFailure(
        expected: AccountSnapshot, current: AccountSnapshot?, outcome: AccountSnapshotStore.RefreshOutcome, cancelled: Bool
    ) -> UsageWindowProbePresentationResult? {
        guard !cancelled, let current,
              current.id == expected.id, current.provider == expected.provider,
              current.configurationGeneration == expected.configurationGeneration else {
            let now = Date()
            return .init(result: .init(accountID: expected.id, status: .cancelled,
                                       startedAt: now, completedAt: now), isCurrentAccount: false)
        }
        if outcome == .superseded {
            return unavailableProbe(accountID: expected.id, category: .processFailure)
        }
        let category: UsageWindowProbeFailureCategory
        switch current.status {
        case .loginRequired: category = .authenticationFailure
        case .codexNotFound: category = .executableUnavailable
        case .notConfigured: category = .notConfigured
        case .timeout: category = .timeout
        case .error, .loading, .offline: category = .processFailure
        case .normal:
            guard outcome.isSuccess else { return unavailableProbe(accountID: expected.id, category: .processFailure) }
            if current.email?.isEmpty == false, current.acceptsIdentity(of: expected) { return nil }
            category = .authenticationFailure
        }
        return unavailableProbe(accountID: expected.id, category: category)
    }

    public static func unavailableProbe(
        accountID: String,
        category: UsageWindowProbeFailureCategory = .notConfigured,
        now: Date = Date()
    ) -> UsageWindowProbePresentationResult {
        UsageWindowProbePresentationResult(
            result: UsageWindowProbeResult(
                accountID: accountID,
                status: .failure,
                startedAt: now,
                completedAt: now,
                failureCategory: category
            )
        )
    }
}

/// Relative levels used by the 12×7 contribution grid.  `.none` is also the
/// explicit no-data state; positive values map to the four visible intensity
/// levels in the reference design.
public enum TokenContributionIntensity: Int, CaseIterable, Equatable, Sendable {
    case none = 0
    case low = 1
    case medium = 2
    case high = 3
    case veryHigh = 4

    public static var noData: Self { .none }
    public static var normal: Self { .medium }
    public static var veryLow: Self { .low }

    /// 분포 정렬 한 번으로 중복 값의 마지막 순위를 유지한 강도표 구성
    public static func levels(for distribution: [Int64]) -> [Int64: Self] {
        let positive = distribution.filter { $0 > 0 }.sorted()
        var levels: [Int64: Self] = [:]
        for (rank, value) in positive.enumerated() {
            levels[value] = intensity(rank: rank, count: positive.count)
        }
        return levels
    }

    /// 양수 분포 순위의 사분위 강도 변환
    private static func intensity(rank: Int, count: Int) -> Self {
        let bucket = min(3, (rank * 4) / max(1, count))
        return [.low, .medium, .high, .veryHigh][bucket]
    }

    public static func level(
        for value: Int64,
        distribution: [Int64]
    ) -> Self {
        guard value > 0 else { return .none }
        let positive = distribution.filter { $0 > 0 }.sorted()
        guard !positive.isEmpty else { return .none }
        let rank = positive.lastIndex(of: value) ?? {
            // A value not present in the supplied distribution is placed just
            // below the next observed value, preserving relative ordering.
            var insertion = 0
            while insertion < positive.count, positive[insertion] < value {
                insertion += 1
            }
            return insertion
        }()
        return intensity(rank: rank, count: positive.count)
    }

    public static func level(for value: Int64, in distribution: [Int64]) -> Self {
        level(for: value, distribution: distribution)
    }
}

/// Non-UI action guards make it easy to test callback state without creating a
/// SwiftUI view or launching an AppKit process.
