import QuotaCore
import QuotaFeatures
import SwiftUI

/// 할당량 상세와 서버 계정 토큰 사용량 표시
public struct AccountDetailView: View {
    public static let minimumWidth: CGFloat = TransientPopoverSizingPolicy.contentWidth
    public static let minimumHeight: CGFloat = TransientPopoverSizingPolicy.contentHeight
    public static let popoverContentSize = TransientPopoverSizingPolicy.preferredContentSize

    @State private var showingIssue = false
    public let account: AccountSnapshot
    public let onRefresh: () -> Void
    public let onSettings: () -> Void
    private let linkedSessionLoader: LinkedSessionLoader?
    public let loadSessionActivity: SessionActivityLoader
    public let loadCachedTokenUsage: TokenUsageSnapshotLookup
    public let refreshTokenUsage: TokenUsageSnapshotRefresh
    public let consumeResetCredit: ResetCreditRunner
    public let runUsageWindowProbe: UsageWindowProbeRunner
    public let onClose: () -> Void
    private let redemption: ResetCreditRedemptionStore
    public let serviceStatus: OpenAIServiceStatusStore?
    public let tokenUsagePreferences: PreferencesStore?

    @Environment(\.accountDisplayNames) private var accountDisplayNames
    @ObservedObject private var probeStore: UsageWindowProbeStore
    @ObservedObject private var accountTokenUsageStore: AccountTokenUsageStore
    @ObservedObject private var manualRequestGate: ManualRequestGate

    public init(
        services: DashboardServices,
        account: AccountSnapshot,
        onRefresh: @escaping () -> Void = {},
        onSettings: @escaping () -> Void = {},
        loadSessionActivity: @escaping SessionActivityLoader = { account in
            .unavailable(accountID: account.id)
        },
        loadCachedTokenUsage: @escaping TokenUsageSnapshotLookup = AccountDashboardDefaults.emptyTokenUsageLookup,
        refreshTokenUsage: @escaping TokenUsageSnapshotRefresh = AccountDashboardDefaults.unavailableTokenUsageRefresh,
        consumeResetCredit: @escaping ResetCreditRunner = ResetCreditDefaults.unavailable,
        runUsageWindowProbe: @escaping UsageWindowProbeRunner = AccountDetailView.defaultProbeRunner,
        onClose: @escaping () -> Void = {},
        serviceStatus: OpenAIServiceStatusStore? = nil,
        tokenUsagePreferences: PreferencesStore? = nil
    ) {
        self.account = account
        self.onRefresh = onRefresh
        self.onSettings = onSettings
        self.linkedSessionLoader = services.linkedSessionLoader
        self.loadSessionActivity = loadSessionActivity
        self.loadCachedTokenUsage = loadCachedTokenUsage
        self.refreshTokenUsage = refreshTokenUsage
        self.consumeResetCredit = consumeResetCredit
        self.runUsageWindowProbe = runUsageWindowProbe
        self.onClose = onClose
        self.probeStore = services.probes
        self.accountTokenUsageStore = services.tokens
        self.manualRequestGate = services.manualGate
        self.redemption = services.redemption
        self.serviceStatus = account.provider.capabilities.serviceStatusURL == nil ? nil :
            services.statuses[account.provider] ?? (account.provider.capabilities.groupsStatusByProduct ? serviceStatus : nil)
        self.tokenUsagePreferences = tokenUsagePreferences
    }

    public var tokenUsageCacheLookup: TokenUsageSnapshotLookup { loadCachedTokenUsage }
    public var tokenUsageUpdate: TokenUsageSnapshotRefresh { refreshTokenUsage }
    public var probeRunner: UsageWindowProbeRunner { runUsageWindowProbe }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 12) {
                header

                AccountQuotaSection(account: displayedAccount)

                if account.provider.capabilities.tokenUsage != nil {
                    if let tokenUsagePreferences {
                        AccountTokenUsagePreferencesView(account: account, preferences: tokenUsagePreferences)
                    } else {
                        AccountTokenUsageView(account: account, store: accountTokenUsageStore)
                    }
                }
                if account.provider.capabilities.sessionActivity != nil { accountActivity }

                if account.provider.capabilities.windowAnchorPing {
                    usageWindowProbeSection
                        .task(id: probeStore.historyConnection(for: account)) {
                            await probeStore.loadHistory(for: account)
                        }
                }

            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(
            minWidth: 0,
            idealWidth: Self.popoverContentSize.width,
            maxWidth: .infinity,
            minHeight: 0,
            idealHeight: Self.popoverContentSize.height,
            maxHeight: .infinity
        )
        .background(Color(red: 0.075, green: 0.085, blue: 0.10))
        .preferredColorScheme(.dark)

    }

    static func issueText(for account: AccountSnapshot) -> String? {
        let reason = account.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = reason.flatMap { $0.isEmpty ? nil : $0 }
        switch account.status {
        case .offline:
            let offline = account.notchRemaining == (nil, nil)
                ? "오프라인 · 저장된 한도가 없습니다."
                : "오프라인 · 마지막으로 확인한 한도입니다."
            return [offline, detail].compactMap { $0 }.joined(separator: "\n")
        case .error, .timeout, .loginRequired, .codexNotFound:
            let title = statusText(for: account)
            guard let detail, detail != title else { return title }
            return title + "\n" + detail
        case .normal:
            return detail
        case .notConfigured, .loading:
            return nil
        }
    }

    /// 공통 자동 전송 설정을 관찰하는 상세 화면의 시간 설정 영역 구성
    @ViewBuilder
    private var usageWindowProbeSection: some View {
        let section = UsageWindowProbeSection(
            account: displayedAccount, probe: currentProbePresentation,
            isRunning: isProbeRunning,
            isConfigured: displayedAccount.status != .notConfigured, onRun: runProbe,
            isConfirming: probeStore.isConfirming(for: account)
        )
        if let tokenUsagePreferences {
            UsageWindowProbePreferencesView(preferences: tokenUsagePreferences, section: section)
        } else {
            section
        }
    }

    /// 서비스별 고정 색상의 독립 배지 표시
    private var serviceBadge: some View { ServiceBadge(provider: account.provider) }

    /// 계정 정보와 버튼에 인접한 조회 시각·상태의 2행 표시
    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(AccountDisplayName.resolved(accountDisplayNames[account.id], slotID: account.id))
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(AccountDisplayName.resolved(accountDisplayNames[account.id], slotID: account.id))
                    serviceBadge
                    Text(account.planTier.displayName)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SubscriptionBadgeStyle.accentColor(for: account.planTier.rank))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(SubscriptionBadgeStyle.backgroundColor(for: account.planTier.rank)))
                        .help(account.planType ?? account.planTier.displayName)
                        .accessibilityLabel("구독 등급 \(account.planTier.displayName)")
                        .overlay {
                            Capsule().strokeBorder(
                                SubscriptionBadgeStyle.accentColor(for: account.planTier.rank).opacity(0.45),
                                lineWidth: 1
                            )
                        }
                    if let serviceStatus {
                        OpenAIServiceStatusBadge(store: serviceStatus, provider: account.provider)
                            .task {
                                if account.status != .offline && serviceStatus.snapshot == nil {
                                    await serviceStatus.refresh().value
                                }
                            }
                    }
                    Button(action: onSettings) {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.appIcon)
                    .foregroundStyle(.secondary)
                    .help("설정 열기")
                    .accessibilityLabel("설정 열기")
                }
                HStack(spacing: 7) {
                    Text(account.email ?? "—")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if account.provider.capabilities.resetCredits {
                        ResetCreditsBadge(account: displayedAccount, consume: consumeResetCredit, redemption: redemption).fixedSize()
                    }
                }
                if let expirationNotice = AccountDashboardFormatting.loginExpirationNotice(for: account) {
                    Text(expirationNotice).font(.caption2).foregroundStyle(.orange)
                        .lineLimit(2).help(expirationNotice)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .center, spacing: 4) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("마지막 조회 \(AccountDashboardFormatting.dateText(displayedAccount.lastUpdated, dateStyle: account.status == .offline ? .short : .none, timeStyle: .medium))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let message = account.status == .offline ? nil : manualRequestGate.message(for: account)
                        Text(message ?? Self.statusText(for: account))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(message == nil ? statusColor : .orange)
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityElement(children: .combine)

                if let issue = Self.issueText(for: account) {
                    Button { showingIssue.toggle() } label: {
                        Image(systemName: account.status == .offline ? "wifi.slash" : "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.appIcon)
                    .help(issue)
                    .accessibilityLabel("계정 조회 상태")
                    .accessibilityValue(issue)
                    .popover(isPresented: $showingIssue, arrowEdge: .bottom) {
                        ScrollView {
                            Text(issue).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(12)
                        }
                        .frame(width: 276)
                        .frame(maxHeight: 160)
                    }
                }

                Button(action: onRefresh) {
                    if account.isRefreshing || accountTokenUsageStore.isLoading(for: account) {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("새로고침", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.appAction)
                .disabled(account.status == .notConfigured || account.status == .offline || account.isRefreshing
                    || account.isResetVerificationPending || accountTokenUsageStore.isLoading(for: account))
                .keyboardShortcut("r", modifiers: [.command])
                .help("이 계정의 할당량과 토큰 사용량 새로고침")
                .accessibilityLabel("계정 새로고침")
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.appIcon)
            .help("닫기")
            .accessibilityLabel("계정 상세 닫기")
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var accountActivity: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("활성 세션")
                    .font(.headline.weight(.semibold))
            }

            Text(activityHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if account.provider.capabilities.usesCurrentLogin && account.email == nil {
                Text("로그인을 확인하면 최근 활동을 표시합니다.").font(.caption).foregroundStyle(.secondary)
            } else if account.status == .notConfigured {
                Text("계정의 CLI 폴더를 등록하면 활성 세션을 확인할 수 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let preferences = tokenUsagePreferences {
                SettingsPreferencesHost(preferences: preferences) { store in
                    CLIActivitySection(
                        account: account,
                        linkedSessionLoader: store.linkedSessions ? linkedSessionLoader : nil,
                        loadSessionActivity: loadSessionActivity
                    )
                }
            } else {
                CLIActivitySection(account: account, loadSessionActivity: loadSessionActivity)
            }
        }
    }

    private var activityHelp: String {
        let rule = "메인 세션에 15분간 활동이 없으면 목록에서 숨깁니다."
        if account.provider.capabilities.usesCurrentLogin {
            return "\(rule)\n이 Mac의 Antigravity CLI 세션만 표시합니다.\n제목이 없으면 이 화면에서만 첫 입력을 짧게 표시합니다."
        }
        return account.provider.capabilities.sessionActivity == .liveProcess
            ? "\(rule)\n선택한 Claude 폴더의 실행 중인 CLI 세션만 표시합니다.\n대화 내용은 표시하지 않습니다."
            : "\(rule)\nCodex Desktop 활동은 표시되지 않을 수 있습니다."
    }

    private var statusColor: Color {
        switch account.status {
        case .notConfigured, .offline:
            return .secondary
        case .normal:
            return QuotaColors.swiftUIColor(
                for: account.overallRemainingPercent ?? account.fiveHourRemainingPercent ?? 0
            )
        case .loading:
            return account.isWaitingForRefresh ? .secondary : .accentColor
        case .loginRequired, .codexNotFound, .timeout, .error:
            return QuotaColors.critical.swiftUIColor
        }
    }

    /// 현재 계정에 속한 Ping 결과만 노출
    private var currentProbePresentation: UsageWindowProbePresentationResult? {
        guard account.status != .notConfigured,
              let probePresentation = probeStore.presentation(for: account),
              probePresentation.isCurrentAccount,
              probePresentation.result.accountID == account.id
        else { return nil }
        return probePresentation
    }

    /// 현재 계정과 Ping 갱신 스냅샷 중 더 최신 한도 우선 표시
    private var displayedAccount: AccountSnapshot {
        if account.status == .offline { return account.quotaForDisplay }
        return AccountDashboardPresentation.accountForDisplay(
            current: account,
            probe: currentProbePresentation
        )
    }

    /// 계정별 공용 저장소의 실행 상태 조회
    private var isProbeRunning: Bool { probeStore.isRunning(for: account) }

    /// 화면 수명과 독립적으로 선택 계정의 초기화 갱신 시작
    private func runProbe() {
        guard account.status != .offline, manualRequestGate.allow(account) else { return }
        probeStore.start(for: account, runner: runUsageWindowProbe)
    }

    /// 계정 조회 상태의 상세 화면 표시명 변환
    public static func statusText(for account: AccountSnapshot) -> String {
        if account.codexUsageAccess?.isBlocked == true { return "사용 제한" }
        if account.status == .codexNotFound && account.provider.capabilities.usesCurrentLogin {
            return "Antigravity CLI를 찾을 수 없습니다."
        }
        if account.provider.capabilities.loginExpiry {
            if account.status == .codexNotFound { return "Claude Cli를 찾을 수 없습니다." }
            if account.status == .normal && account.lastUpdated == nil { return "사용량 대기" }
            if account.status == .normal, let updated = account.lastUpdated, Date().timeIntervalSince(updated) > 900 { return "마지막 조회값" }
        }
        return account.status == .loading && account.isWaitingForRefresh ? "조회 대기" : statusText(for: account.status)
    }

    /// 실제 요청·정상·실패 상태의 표시명 변환
    public static func statusText(for status: AccountStatus) -> String {
        switch status {
        case .notConfigured:
            return "연결할 계정이 설정되지 않았습니다."
        case .normal:
            return "정상"
        case .offline:
            return "오프라인"
        case .loading:
            return "조회 중"
        case .loginRequired:
            return "로그인이 필요합니다."
        case .codexNotFound:
            return "Codex Cli를 찾을 수 없습니다."
        case .timeout:
            return "시간 초과"
        case .error:
            return "조회 실패"
        }
    }

    public static let defaultProbeRunner: UsageWindowProbeRunner = { account in
        AccountDashboardDefaults.unavailableProbe(accountID: account.id)
    }
}
