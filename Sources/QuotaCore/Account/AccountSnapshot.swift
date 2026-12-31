import Foundation

/// State for one connection. The legacy flat coding keys are kept for migration.
public struct AccountSnapshot: Identifiable, Codable, Equatable, Sendable {
    public package(set) var id: String
    /// 동일 슬롯의 제공자별 화면·캐시 식별
    public var provider: AccountProvider = .codex
    /// 경로 변경 시 상세 화면 상태를 분리하는 비영속 슬롯 세대
    public var connectionID: UUID?
    public var configurationGeneration = 0
    /// 최초 조회 전 대기와 실제 로딩의 비영속 구분
    public var isWaitingForRefresh = false
    public struct WindowObservation: Equatable, Sendable {
        public package(set) var resetVerificationPending: Bool = false
        public package(set) var resetAt: Date?
        public package(set) var windowMinutes: Double?
        public package(set) var resetObservation: ResetTimeObservation = .checking
        public package(set) var resetEvidence: ResetTimeEvidence?
        public package(set) var resetSegmentID: UUID?
        public package(set) var usedPercent: Double?
    }

    public package(set) var observations: [String: WindowObservation] = [
        "primary": WindowObservation(), "secondary": WindowObservation()
    ]
    public var isResetVerificationPending: Bool {
        get { observations.values.contains(where: \.resetVerificationPending) }
        set {
            for id in observations.keys { observations[id]?.resetVerificationPending = newValue }
        }
    }
    public var isRefreshing: Bool { status == .loading && !isWaitingForRefresh }
    /// 서버의 통합 리셋권 잔여 개수와 선택적 소멸일 목록
    public var resetCredits: RateLimitResetCredits?
    public var email: String?
    public var planType: String?
    /// 공식 Claude 인증 응답의 선택적 로그인 만료 시각
    public var loginExpiresAt: Date?
    private var modelIDs: [String] = []
    public var additionalWindows: [QuotaWindow] {
        get {
            modelIDs.compactMap { id in
                guard let observation = observations[id] else { return nil }
                return QuotaWindow(id: id, kind: .model, remaining: observation.usedPercent.map { 100 - $0 },
                                   resetAt: observation.resetAt, minutes: observation.windowMinutes)
            }
        }
        set {
            for id in modelIDs { observations[id] = nil }
            modelIDs.removeAll(keepingCapacity: true)
            for window in newValue where window.kind == .model && !window.id.isEmpty && observations[window.id] == nil {
                var observation = WindowObservation()
                observation.usedPercent = window.remaining.map { 100 - Self.clampPercent($0) }
                observation.resetAt = window.resetAt
                observation.windowMinutes = window.minutes
                if provider.capabilities.resetClock == .fixed, let reset = window.resetAt, reset.timeIntervalSince1970.isFinite {
                    observation.resetObservation = .stableObserved
                }
                observations[window.id] = observation
                modelIDs.append(window.id)
            }
        }
    }
    /// Detail-only service pools never enter the notch or reset scheduling.
    public var detailWindows: [QuotaWindow] = []
    public var hasNoFixedLimit = false
    /// 사용률·초기화 시각과 독립적인 서버 제한 관측
    public var codexUsageAccess: CodexUsageAccess?
    /// Keep a restriction across transient failures without displaying a stale email.
    /// Deliberately omitted from CodingKeys.
    package var restrictionOwner: String?
    /// Live verification only, never persisted or restored from the cache.
    package var verifiedLoginID: String?
    /// Cache ownership never grants permission to Ping.
    package var quotaOwnerID: String?
    /// Unverified offline readings are deliberately absent from CodingKeys and live observations.
    package struct OfflineReading: Equatable, Sendable {
        let date: Date
        let short: QuotaWindow
        let weekly: QuotaWindow

        package init?(_ snapshot: StoredQuota, now: Date = Date()) {
            guard let updated = snapshot.lastUpdated, updated <= now,
                  updated.addingTimeInterval(CachePolicy.lifetime) > now else { return nil }
            date = updated
            let first = snapshot.remainingPercent ?? snapshot.usedPercent.map { 100 - $0 }
            let second = snapshot.secondaryRemainingPercent ?? snapshot.secondaryUsedPercent.map { 100 - $0 }
            guard first != nil || second != nil else { return nil }
            short = .init(id: "primary", kind: .primary, remaining: first,
                          resetAt: snapshot.resetAt, minutes: snapshot.primaryWindowMinutes)
            weekly = .init(id: "secondary", kind: .secondary, remaining: second,
                           resetAt: snapshot.secondaryResetAt, minutes: snapshot.secondaryWindowMinutes)
        }
    }
    package var offlineReading: OfflineReading?
    package var ambiguousPingQuota = false
    /// 고정 5시간·주간 알림을 적용할 수 있는 구간 여부
    public var supportsStandardQuotaWindows: Bool {
        (primaryWindowMinutes == nil || primaryWindowMinutes == 300)
            && (secondaryWindowMinutes == nil || secondaryWindowMinutes == 10080)
    }
    /// 5시간 정보가 일부 남아 있거나 주간 길이가 불분명하면 단독 구간으로 간주하지 않는다.
    package var hasOnlyWeeklyPingWindow: Bool {
        provider.capabilities.windowAnchorPing && !ambiguousPingQuota
            && secondaryWindowMinutes == 10080 && secondaryUsedPercent != nil
            && primaryUsedPercent == nil && primaryWindowMinutes == nil && primaryResetAt == nil
    }

    package var hasPingBalance: Bool {
        guard status == .normal, !isWaitingForRefresh, supportsStandardQuotaWindows, !ambiguousPingQuota,
              !hasNoFixedLimit, codexUsageAccess?.isBlocked != true,
              let weekly = secondaryRemainingPercent, weekly > 0 else { return false }
        return primaryRemainingPercent.map { $0 > 0 } ?? hasOnlyWeeklyPingWindow
    }

    /// 현재 정상 응답에서 확인한 변화; 캐시 복원과 다음 조회 간 재사용 제외
    public var resetChanges: [QuotaResetChange] = []
    public var lastUpdated: Date?
    public var status: AccountStatus
    public var errorMessage: String?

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
        self.status = status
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

    public static func loading(id: String) -> AccountSnapshot {
        AccountSnapshot(id: id, status: .loading)
    }

    /// 캐시 로딩의 식별 정보 최초 보완 허용; 기존 로그인·구독·경로 세대 변경 차단
    public func acceptsIdentity(of other: AccountSnapshot) -> Bool {
        AccountIdentityGuard.accept(other, for: self, allowInitialIdentity: true)
    }

    public static func notConfigured(id: String) -> AccountSnapshot {
        AccountSnapshot(id: id, status: .notConfigured)
    }

    public static func clampPercent(_ value: Double) -> Double {
        if value.isNaN || value == -.infinity { return 0 }
        if value == .infinity { return 100 }
        return min(100, max(0, value))
    }

    package static func usedPercent(fromRemaining value: Double?) -> Double? {
        value.map { clampPercent(100 - clampPercent($0)) }
    }

    private enum CodingKeys: String, CodingKey {
        case additionalWindows, detailWindows, hasNoFixedLimit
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
        detailWindows = try container.decodeIfPresent([QuotaWindow].self, forKey: .detailWindows) ?? []
        additionalWindows = try container.decodeIfPresent([QuotaWindow].self, forKey: .additionalWindows) ?? []
        hasNoFixedLimit = try container.decodeIfPresent(Bool.self, forKey: .hasNoFixedLimit) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(resetCredits, forKey: .resetCredits)
        if !detailWindows.isEmpty { try container.encode(detailWindows, forKey: .detailWindows) }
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
