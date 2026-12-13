import Foundation
import QuotaCore

/// Immutable snapshot consumed by the UI for one account.
public struct AccountState: Identifiable, Codable, Equatable, Sendable {
    public internal(set) var id: String
    /// 동일 슬롯의 제공자별 화면·캐시 식별
    public var provider: AccountProvider = .codex
    /// 경로 변경 시 상세 화면 상태를 분리하는 비영속 슬롯 세대
    public var configurationGeneration = 0
    /// 최초 조회 전 대기와 실제 로딩의 비영속 구분
    public var isWaitingForRefresh = false
    /// 한도별 재확인 상태; 계정 전체 상태는 통합 속성으로 제공
    public var isPrimaryResetVerificationPending = false
    public var isSecondaryResetVerificationPending = false
    public var isResetVerificationPending: Bool {
        get { isPrimaryResetVerificationPending || isSecondaryResetVerificationPending }
        set {
            isPrimaryResetVerificationPending = newValue
            isSecondaryResetVerificationPending = newValue
        }
    }
    public var isRefreshing: Bool { status == .loading && !isWaitingForRefresh }
    /// 서버의 통합 리셋권 잔여 개수와 선택적 소멸일 목록
    public var resetCredits: RateLimitResetCredits?
    public var email: String?
    public var planType: String?
    /// 공식 Claude 인증 응답의 선택적 로그인 만료 시각
    public var loginExpiresAt: Date?
    public var additionalWindows: [QuotaWindow] = []
    public var hasNoFixedLimit = false
    /// 사용률·초기화 시각과 독립적인 서버 제한 관측
    public var codexUsageAccess: CodexUsageAccess?
    /// Keep a restriction across transient failures without displaying a stale email.
    /// Deliberately omitted from CodingKeys.
    var restrictionOwner: String?
    public var primaryResetAt: Date?
    public var secondaryResetAt: Date?
    /// 서버가 제공한 실제 한도 구간 길이와 구버전 기본 구간의 구분
    public var primaryWindowMinutes: Double?
    public var secondaryWindowMinutes: Double?
    /// 고정 5시간·주간 알림을 적용할 수 있는 구간 여부
    public var supportsStandardQuotaWindows: Bool {
        (primaryWindowMinutes == nil || primaryWindowMinutes == 300)
            && (secondaryWindowMinutes == nil || secondaryWindowMinutes == 10080)
    }
    /// 현재 조회와 유효한 저장 근거에서 도출한 초기화 시각 관측
    public var primaryResetObservation: ResetTimeObservation = .checking
    public var secondaryResetObservation: ResetTimeObservation = .checking
    /// 경로별 캐시에서 복원한 현재 구간의 고정 관측 근거
    public var primaryResetEvidence: ResetTimeEvidence?
    public var secondaryResetEvidence: ResetTimeEvidence?
    /// 현재 실행의 한도별 관측 구간; 영속 캐시·재실행 간 재사용 제외
    public var primaryResetSegmentID: UUID?
    public var secondaryResetSegmentID: UUID?
    /// 현재 정상 응답에서 확인한 변화; 캐시 복원과 다음 조회 간 재사용 제외
    public var resetChanges: [QuotaResetChange] = []
    public var lastUpdated: Date?
    public var status: AccountStatus
    public var errorMessage: String?
    private var normalizedPrimaryUsedPercent: Double?
    private var normalizedSecondaryUsedPercent: Double?

    /// The rolling five-hour quota reported as `rateLimits.primary`.
    public var primaryUsedPercent: Double? {
        get { normalizedPrimaryUsedPercent }
        set { normalizedPrimaryUsedPercent = newValue.map(Self.clampPercent) }
    }

    public var primaryRemainingPercent: Double? {
        get { normalizedPrimaryUsedPercent.map { Self.clampPercent(100 - $0) } }
        set { normalizedPrimaryUsedPercent = Self.usedPercent(fromRemaining: newValue) }
    }

    /// The overall quota reported as `rateLimits.secondary`.
    public var secondaryUsedPercent: Double? {
        get { normalizedSecondaryUsedPercent }
        set { normalizedSecondaryUsedPercent = newValue.map(Self.clampPercent) }
    }

    public var secondaryRemainingPercent: Double? {
        get { normalizedSecondaryUsedPercent.map { Self.clampPercent(100 - $0) } }
        set { normalizedSecondaryUsedPercent = Self.usedPercent(fromRemaining: newValue) }
    }

    public var fiveHourRemainingPercent: Double? { primaryRemainingPercent }
    public var overallRemainingPercent: Double? { secondaryRemainingPercent }

    /// Compatibility aliases for callers and persisted payloads created before
    /// primary/secondary quotas were modeled separately.
    public var usedPercent: Double? {
        get { primaryUsedPercent }
        set {
            primaryUsedPercent = newValue
            secondaryUsedPercent = newValue
        }
    }

    public var remainingPercent: Double? {
        get { primaryRemainingPercent }
        set {
            primaryRemainingPercent = newValue
            secondaryRemainingPercent = newValue
        }
    }

    public var resetAt: Date? {
        get { primaryResetAt }
        set { primaryResetAt = newValue }
    }

    public init(
        id: String,
        email: String? = nil,
        planType: String? = nil,
        primaryUsedPercent: Double? = nil,
        secondaryUsedPercent: Double? = nil,
        primaryRemainingPercent: Double? = nil,
        secondaryRemainingPercent: Double? = nil,
        primaryResetAt: Date? = nil,
        secondaryResetAt: Date? = nil,
        primaryWindowMinutes: Double? = nil,
        secondaryWindowMinutes: Double? = nil,
        usedPercent: Double? = nil,
        remainingPercent: Double? = nil,
        resetAt: Date? = nil,
        resetCredits: RateLimitResetCredits? = nil,
        lastUpdated: Date? = nil,
        status: AccountStatus,
        errorMessage: String? = nil,
        provider: AccountProvider = .codex
    ) {
        self.provider = provider
        self.resetCredits = resetCredits
        self.id = id
        self.email = email
        self.planType = planType
        self.primaryResetAt = primaryResetAt ?? resetAt
        self.secondaryResetAt = secondaryResetAt
        self.primaryWindowMinutes = primaryWindowMinutes
        self.secondaryWindowMinutes = secondaryWindowMinutes
        self.lastUpdated = lastUpdated
        self.status = status
        self.errorMessage = errorMessage

        let legacyUsed = usedPercent ?? Self.usedPercent(fromRemaining: remainingPercent)
        self.normalizedPrimaryUsedPercent = primaryUsedPercent.map(Self.clampPercent)
            ?? Self.usedPercent(fromRemaining: primaryRemainingPercent)
            ?? legacyUsed.map(Self.clampPercent)
        self.normalizedSecondaryUsedPercent = secondaryUsedPercent.map(Self.clampPercent)
            ?? Self.usedPercent(fromRemaining: secondaryRemainingPercent)

        // Legacy in-memory callers supplied one quota that powered both the
        // number and ring. Preserve that visual behavior until refresh.
        if primaryUsedPercent == nil,
           primaryRemainingPercent == nil,
           secondaryUsedPercent == nil,
           secondaryRemainingPercent == nil,
           let legacyUsed {
            self.normalizedSecondaryUsedPercent = Self.clampPercent(legacyUsed)
            self.secondaryResetAt = resetAt
        }
    }

    public static func loading(id: String) -> AccountState {
        AccountState(id: id, status: .loading)
    }

    /// 캐시 로딩의 식별 정보 최초 보완 허용; 기존 로그인·구독·경로 세대 변경 차단
    public func acceptsIdentity(of other: AccountState) -> Bool {
        guard id == other.id, provider == other.provider, configurationGeneration == other.configurationGeneration else { return false }
        if status == .loading, email == nil, planType == nil { return true }
        return email == other.email && planType == other.planType
    }

    public static func notConfigured(id: String) -> AccountState {
        AccountState(id: id, status: .notConfigured)
    }

    public static func clampPercent(_ value: Double) -> Double {
        if value.isNaN || value == -.infinity { return 0 }
        if value == .infinity { return 100 }
        return min(100, max(0, value))
    }

    private static func usedPercent(fromRemaining value: Double?) -> Double? {
        value.map { clampPercent(100 - clampPercent($0)) }
    }

    private enum CodingKeys: String, CodingKey {
        case additionalWindows, hasNoFixedLimit
        case id, email, planType, resetCredits, provider, codexUsageAccess, loginExpiresAt
        case primaryUsedPercent, secondaryUsedPercent
        case primaryRemainingPercent, secondaryRemainingPercent
        case primaryResetAt, secondaryResetAt, primaryWindowMinutes, secondaryWindowMinutes
        case usedPercent, remainingPercent, resetAt
        case lastUpdated, status, errorMessage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            email: try container.decodeIfPresent(String.self, forKey: .email),
            planType: try container.decodeIfPresent(String.self, forKey: .planType),
            primaryUsedPercent: try container.decodeIfPresent(Double.self, forKey: .primaryUsedPercent),
            secondaryUsedPercent: try container.decodeIfPresent(Double.self, forKey: .secondaryUsedPercent),
            primaryRemainingPercent: try container.decodeIfPresent(Double.self, forKey: .primaryRemainingPercent),
            secondaryRemainingPercent: try container.decodeIfPresent(Double.self, forKey: .secondaryRemainingPercent),
            primaryResetAt: try container.decodeIfPresent(Date.self, forKey: .primaryResetAt),
            secondaryResetAt: try container.decodeIfPresent(Date.self, forKey: .secondaryResetAt),
            primaryWindowMinutes: try container.decodeIfPresent(Double.self, forKey: .primaryWindowMinutes),
            secondaryWindowMinutes: try container.decodeIfPresent(Double.self, forKey: .secondaryWindowMinutes),
            usedPercent: try container.decodeIfPresent(Double.self, forKey: .usedPercent),
            remainingPercent: try container.decodeIfPresent(Double.self, forKey: .remainingPercent),
            resetAt: try container.decodeIfPresent(Date.self, forKey: .resetAt),
            resetCredits: try container.decodeIfPresent(RateLimitResetCredits.self, forKey: .resetCredits),
            lastUpdated: try container.decodeIfPresent(Date.self, forKey: .lastUpdated),
            status: try container.decode(AccountStatus.self, forKey: .status),
            errorMessage: try container.decodeIfPresent(String.self, forKey: .errorMessage),
            provider: try container.decodeIfPresent(AccountProvider.self, forKey: .provider) ?? .codex
        )
        codexUsageAccess = try container.decodeIfPresent(CodexUsageAccess.self, forKey: .codexUsageAccess)
        loginExpiresAt = try container.decodeIfPresent(Date.self, forKey: .loginExpiresAt)
        additionalWindows = try container.decodeIfPresent([QuotaWindow].self, forKey: .additionalWindows) ?? []
        hasNoFixedLimit = try container.decodeIfPresent(Bool.self, forKey: .hasNoFixedLimit) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(resetCredits, forKey: .resetCredits)
        if !additionalWindows.isEmpty { try container.encode(additionalWindows, forKey: .additionalWindows) }
        if hasNoFixedLimit { try container.encode(true, forKey: .hasNoFixedLimit) }
        try container.encode(id, forKey: .id)
        try container.encode(provider, forKey: .provider)
        try container.encodeIfPresent(email, forKey: .email)
        try container.encodeIfPresent(planType, forKey: .planType)
        try container.encodeIfPresent(codexUsageAccess, forKey: .codexUsageAccess)
        try container.encodeIfPresent(loginExpiresAt, forKey: .loginExpiresAt)
        try container.encodeIfPresent(primaryUsedPercent, forKey: .primaryUsedPercent)
        try container.encodeIfPresent(secondaryUsedPercent, forKey: .secondaryUsedPercent)
        try container.encodeIfPresent(primaryRemainingPercent, forKey: .primaryRemainingPercent)
        try container.encodeIfPresent(secondaryRemainingPercent, forKey: .secondaryRemainingPercent)
        try container.encodeIfPresent(primaryWindowMinutes, forKey: .primaryWindowMinutes)
        try container.encodeIfPresent(secondaryWindowMinutes, forKey: .secondaryWindowMinutes)
        try container.encodeIfPresent(primaryResetAt, forKey: .primaryResetAt)
        try container.encodeIfPresent(secondaryResetAt, forKey: .secondaryResetAt)
        try container.encodeIfPresent(usedPercent, forKey: .usedPercent)
        try container.encodeIfPresent(remainingPercent, forKey: .remainingPercent)
        try container.encodeIfPresent(resetAt, forKey: .resetAt)
        try container.encodeIfPresent(lastUpdated, forKey: .lastUpdated)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(errorMessage, forKey: .errorMessage)
    }
}
