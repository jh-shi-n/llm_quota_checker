import QuotaCore
import QuotaFeatures
// 목적: 제공자별 할당량 비율·초기화 예정 시각 표시
// 이용처: 계정 상세의 5시간·주간 할당량 카드
// 사용방법: AccountQuotaSection(account:) 구성
// 실행 예시: AccountQuotaSection(account: state)
import SwiftUI

/// 제공자별 예정 시각 표시 기준을 적용한 두 할당량 카드
public struct AccountQuotaSection: View {
    public let account: AccountSnapshot

    /// 현재 계정의 할당량·예정 시각 스냅샷 연결
    public init(account: AccountSnapshot) {
        self.account = account
    }

    static func unavailableText(for account: AccountSnapshot) -> String {
        switch account.status {
        case .normal: return "한도 정보 없음"
        case .loading: return "할당량 조회 중…"
        case .timeout: return "할당량 조회 시간이 초과되었습니다."
        case .error where account.codexUsageAccess?.isBlocked != true: return "할당량을 조회하지 못했습니다."
        default: return AccountDetailView.statusText(for: account)
        }
    }

    static func modelTitle(_ id: String) -> String {
        let name = id.hasPrefix("model:") ? String(id.dropFirst("model:".count)) : id
        return name + " · 주간"
    }

    /// 화면의 두 자리는 고정하되, 조회 결과와 알림 대상에는 빈 구간을 추가하지 않는다.
    static func standardCards(for account: AccountSnapshot) -> [QuotaWindow] {
        guard ![.notConfigured, .loginRequired, .codexNotFound].contains(account.status),
              !account.hasNoFixedLimit else { return [] }
        let windows: [QuotaWindow]
        switch account.quotaReport {
        case .windows(let reported): windows = reported.filter { $0.kind != .model }
        case .unavailable: windows = []
        case .unlimited: return []
        }
        guard account.supportsStandardQuotaWindows else { return windows }
        return [
            windows.first { $0.kind == .primary }
                ?? QuotaWindow(id: "primary", kind: .primary, remaining: nil, resetAt: nil, minutes: 300),
            windows.first { $0.kind == .secondary }
                ?? QuotaWindow(id: "secondary", kind: .secondary, remaining: nil, resetAt: nil, minutes: 10080)
        ]
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("현재 할당량")
                        .font(.headline.weight(.semibold))
                        .fixedSize()
                    if let notice = AccountDashboardFormatting.fiveHourResetNotice(for: account, now: context.date) {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                if !account.supportsStandardQuotaWindows {
                    Text("이 시간 구간의 자동 초기화 알림은 지원하지 않습니다.").font(.caption).foregroundStyle(.secondary)
                }
                let standard = Self.standardCards(for: account)
                if !standard.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(standard) { window in
                            let primary = window.kind == .primary
                            let title = AccountDashboardFormatting.quotaWindowTitle(minutes: window.minutes, primary: primary)
                            quotaCard(title: title, subtitle: title, remaining: window.remaining, resetAt: window.resetAt,
                                      observation: primary ? account.primaryResetObservation : account.secondaryResetObservation,
                                      isVerificationPending: primary ? account.isPrimaryResetVerificationPending : account.isSecondaryResetVerificationPending,
                                      now: context.date)
                        }
                    }
                }
                if !account.detailWindows.isEmpty {
                    Text("Claude · GPT 공동 한도").font(.subheadline.weight(.semibold))
                    ForEach(account.detailWindows) { window in
                        HStack {
                            Text(AccountDashboardFormatting.quotaWindowTitle(minutes: window.minutes, primary: window.kind == .primary))
                            Spacer()
                            Text(window.remaining.map { "\(Int($0.rounded()))% 남음" } ?? "—")
                            Text(window.resetAt == nil ? "초기화 시각 미제공" :
                                AccountDashboardFormatting.remainingTimeText(until: window.resetAt, now: context.date))
                                .foregroundStyle(.secondary)
                        }.font(.caption)
                    }
                }
                switch account.quotaReport {
                case .windows(let windows):
                    ForEach(windows.filter { $0.kind == .model }) { window in
                        HStack {
                            Text(Self.modelTitle(window.id)).lineLimit(1)
                            Spacer()
                            Text(window.remaining.map { "\(Int($0.rounded()))% 남음" } ?? "—")
                            Text(AccountDashboardFormatting.remainingTimeText(until: window.resetAt, now: context.date))
                                .foregroundStyle(.secondary)
                        }.font(.caption)
                    }
                case .unlimited:
                    Text("고정 한도 없음 · 크레딧 차감").font(.callout)
                case .unavailable:
                    if account.detailWindows.isEmpty && (standard.isEmpty || account.status != .normal) {
                        Text(Self.unavailableText(for: account))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// 제공자별 확인 기준을 통과한 미래 예정 시각의 날짜·카운트다운 표시
    @ViewBuilder
    private func quotaCard(
        title: String,
        subtitle: String,
        remaining: Double?,
        resetAt: Date?,
        observation: ResetTimeObservation,
        isVerificationPending: Bool,
        now: Date
    ) -> some View {
        let displayedReset = AccountDashboardFormatting.observedResetDate(
            resetAt, observation: observation, status: account.status, now: now, provider: account.provider
        )
        let scheduleStatus = resetAt == nil && account.status == .normal
            ? (remaining == nil ? "한도 정보 없음" : "초기화 시각 미제공")
            : AccountDashboardFormatting.resetScheduleStatusText(
                resetAt, observation: observation, status: account.status, now: now, provider: account.provider
            )
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityLabel(subtitle)

            HStack(alignment: .center, spacing: 10) {
                DashboardQuotaRing(remainingPercent: remaining)
                    .frame(width: 72, height: 72)

                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("남은 시간")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(AccountDashboardFormatting.remainingTimeText(until: displayedReset, now: now))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("초기화")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        ViewThatFits(in: .horizontal) {
                            Text(AccountDashboardFormatting.dateText(displayedReset))
                                .fixedSize()
                            if let displayedReset {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(displayedReset, format: .dateTime.month(.twoDigits).day(.twoDigits))
                                    Text(displayedReset, style: .time)
                                }
                            }
                        }
                        .font(.caption.weight(.medium))
                        .accessibilityLabel(AccountDashboardFormatting.dateText(displayedReset))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(isVerificationPending ? "조회 중" : scheduleStatus)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.07))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(subtitle), \(remaining.map { QuotaDonutView.percentText($0) } ?? "—")")
    }
}

/// A quota ring whose value can be selected independently of the account's
/// compact dual-window donut.
struct DashboardQuotaRing: View {
    let remainingPercent: Double?

    var body: some View {
        let value = remainingPercent.map(QuotaColors.clampedPercent)
        let progress = (value ?? 0) / 100
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.16), lineWidth: 9)
            if let value {
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(
                        QuotaColors.swiftUIColor(for: value),
                        style: StrokeStyle(lineWidth: 9, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    Text(QuotaDonutView.percentText(value))
                        .font(.system(size: 19, weight: .semibold, design: .rounded))
                    Text("남음")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("—")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel("Quota \(value.map { QuotaDonutView.percentText($0) } ?? "unavailable")")
    }
}
