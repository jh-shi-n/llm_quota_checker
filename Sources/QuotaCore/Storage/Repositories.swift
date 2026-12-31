import Foundation
public enum PreferenceKeys {
    package static let legacySettings = [
        accountPaths, enabledAccountIDs, accountDisplayOrder, accountDisplayNames, refreshIntervalMinutes,
        resetReminderMinutes, automaticResetPingEnabled, automaticRefreshEnabled, launchAtLogin,
        showAccountLabels, notchDisplayStyle, activityNotificationDurationSeconds
    ]
    public static let tokenUsageOptions = "CodexQuotaMonitor.tokenUsageOptions"
    public static let settingsBundle = "CodexQuotaMonitor.settings.v1"
    public static let refreshIntervalMinutes = "CodexQuotaMonitor.refreshIntervalMinutes"
    public static let resetReminderMinutes = "CodexQuotaMonitor.resetReminderMinutes"
    public static let automaticResetPingEnabled = "CodexQuotaMonitor.automaticResetPingEnabled"
    public static let automaticRefreshEnabled = "CodexQuotaMonitor.automaticRefreshEnabled"
    public static let accountPaths = "CodexQuotaMonitor.accountPaths"
    public static let enabledAccountIDs = "CodexQuotaMonitor.enabledAccountIDs"
    public static let accountDisplayOrder = "CodexQuotaMonitor.accountDisplayOrder"
    public static let accountDisplayNames = "CodexQuotaMonitor.accountDisplayNames"
    public static let launchAtLogin = "CodexQuotaMonitor.launchAtLogin"
    public static let notchDisplayStyle = "CodexQuotaMonitor.notchDisplayStyle"
    public static let linkedSessions = "CodexQuotaMonitor.linkedSessions"
    public static let showAccountLabels = "CodexQuotaMonitor.showAccountLabels"
    public static let activityNotificationDurationSeconds = "CodexQuotaMonitor.activityNotificationDurationSeconds"
    public static let lastSuccessfulQuotaSnapshots = "CodexQuotaMonitor.lastSuccessfulQuotaSnapshots"
}

/// 인증정보·원본 응답을 제외한 최근 정상 할당량의 SQLite 저장 자료형
public struct StoredQuota: Codable, Equatable, Sendable {
    public let usedPercent: Double?
    public let remainingPercent: Double?
    public let resetAt: Date?
    public let secondaryUsedPercent: Double?
    public let secondaryRemainingPercent: Double?
    public let secondaryResetAt: Date?
    public let primaryWindowMinutes: Double?
    public let secondaryWindowMinutes: Double?
    public let resetCredits: RateLimitResetCredits?
    public let lastUpdated: Date?
    public let email: String?
    public let planType: String?
    public package(set) var primaryResetEvidence: ResetTimeEvidence?
    public package(set) var secondaryResetEvidence: ResetTimeEvidence?
    public package(set) var modelResetEvidence: [String: ResetTimeEvidence]?
    public let additionalWindows: [QuotaWindow]?
    public let detailWindows: [QuotaWindow]?
    public let hasNoFixedLimit: Bool?
    public let provider: AccountProvider?
    package let quotaOwnerID: String?

    public var primaryUsedPercent: Double? { usedPercent }
    public var primaryRemainingPercent: Double? { remainingPercent }
    public var primaryResetAt: Date? { resetAt }

    public init(
        usedPercent: Double? = nil,
        remainingPercent: Double? = nil,
        resetAt: Date? = nil,
        secondaryUsedPercent: Double? = nil,
        secondaryRemainingPercent: Double? = nil,
        secondaryResetAt: Date? = nil,
        primaryWindowMinutes: Double? = nil,
        secondaryWindowMinutes: Double? = nil,
        resetCredits: RateLimitResetCredits? = nil,
        lastUpdated: Date? = nil,
        email: String? = nil,
        planType: String? = nil,
        primaryResetEvidence: ResetTimeEvidence? = nil,
        secondaryResetEvidence: ResetTimeEvidence? = nil,
        modelResetEvidence: [String: ResetTimeEvidence]? = nil,
        additionalWindows: [QuotaWindow]? = nil, detailWindows: [QuotaWindow]? = nil, hasNoFixedLimit: Bool? = nil,
        provider: AccountProvider? = .codex, quotaOwnerID: String? = nil
    ) {
        self.quotaOwnerID = quotaOwnerID
        self.usedPercent = usedPercent.map(AccountSnapshot.clampPercent)
        self.remainingPercent = remainingPercent.map(AccountSnapshot.clampPercent)
        self.resetAt = resetAt
        self.secondaryUsedPercent = secondaryUsedPercent.map(AccountSnapshot.clampPercent)
        self.secondaryRemainingPercent = secondaryRemainingPercent.map(AccountSnapshot.clampPercent)
        self.secondaryResetAt = secondaryResetAt
        self.primaryWindowMinutes = primaryWindowMinutes
        self.secondaryWindowMinutes = secondaryWindowMinutes
        self.resetCredits = resetCredits
        self.lastUpdated = lastUpdated
        self.email = email
        self.planType = planType
        self.primaryResetEvidence = primaryResetEvidence
        self.secondaryResetEvidence = secondaryResetEvidence
        self.modelResetEvidence = modelResetEvidence
        self.additionalWindows = additionalWindows
        self.detailWindows = detailWindows
        self.hasNoFixedLimit = hasNoFixedLimit
        self.provider = provider
    }
}

/// 인증 정보 없이 저장 가능한 앱 설정의 명시적 허용 목록
public struct AppPreferencesPayload: Codable, Equatable, Sendable {
    public var accountPaths: [String]
    public var enabledAccountIDs: [String]
    public var accountDisplayOrder: [String]
    public var refreshIntervalMinutes: Int
    public var resetReminderMinutes: Int
    public var activityNotificationDurationSeconds: Int
    public var linkedSessions: Bool?
    public var showAccountLabels: Bool
    public var launchAtLogin: Bool
    /// 이전 JSON의 필드 누락과 기존 멤버별 초기화 호출 호환
    public var accountDisplayNames: [String: String]? = nil
    public var quotaDecimalPlaces: [String: Int]? = nil
    /// 이전 설정의 필드 누락을 허용하는 토큰 차트·보관 정책
    public var tokenUsageOptions: TokenUsageOptions? = nil
    /// 이전 설정의 필드 누락은 자동 Ping 미사용으로 처리
    public var automaticResetPingEnabled: Bool? = nil
    public var automaticPingProviders: [String]? = nil
    public var automaticRefreshEnabled: Bool? = nil
    /// 누락·알 수 없는 스타일의 링 기본값 호환을 위한 원시 문자열
    public var notchDisplayStyle: String? = nil
    public var pingModel: PingModelSelection? = nil
    public var fixedModels: [String: FixedPingModel]? = nil

    /// 기존 정규화 경로와 동일한 키를 사용하는 설정 로드 어댑터
    @MainActor package var preferenceValues: [String: Any] {
        [
            PreferenceKeys.accountPaths: accountPaths,
            PreferenceKeys.enabledAccountIDs: enabledAccountIDs,
            PreferenceKeys.accountDisplayOrder: accountDisplayOrder,
            PreferenceKeys.accountDisplayNames: accountDisplayNames ?? [:],
            PreferenceKeys.tokenUsageOptions: tokenUsageOptions ?? TokenUsageOptions(),
            PreferenceKeys.refreshIntervalMinutes: refreshIntervalMinutes,
            PreferenceKeys.resetReminderMinutes: resetReminderMinutes,
            PreferenceKeys.automaticResetPingEnabled: automaticResetPingEnabled ?? false,
            PreferenceKeys.automaticRefreshEnabled: automaticRefreshEnabled ?? true,
            PreferenceKeys.activityNotificationDurationSeconds: activityNotificationDurationSeconds,
            PreferenceKeys.linkedSessions: linkedSessions ?? false,
            PreferenceKeys.showAccountLabels: showAccountLabels,
            PreferenceKeys.notchDisplayStyle: notchDisplayStyle ?? "ring",
            PreferenceKeys.launchAtLogin: launchAtLogin,
        ]
    }

    package init(
        accountPaths: [String],
        enabledAccountIDs: [String],
        accountDisplayOrder: [String],
        refreshIntervalMinutes: Int,
        resetReminderMinutes: Int,
        activityNotificationDurationSeconds: Int,
        linkedSessions: Bool? = nil,
        showAccountLabels: Bool,
        launchAtLogin: Bool,
        accountDisplayNames: [String: String]? = nil,
        quotaDecimalPlaces: [String: Int]? = nil,
        tokenUsageOptions: TokenUsageOptions? = nil,
        automaticResetPingEnabled: Bool? = nil,
        automaticPingProviders: [String]? = nil,
        automaticRefreshEnabled: Bool? = nil,
        notchDisplayStyle: String? = nil,
        pingModel: PingModelSelection? = nil,
        fixedModels: [String: FixedPingModel]? = nil
    ) {
        self.accountPaths = accountPaths
        self.enabledAccountIDs = enabledAccountIDs
        self.accountDisplayOrder = accountDisplayOrder
        self.refreshIntervalMinutes = refreshIntervalMinutes
        self.resetReminderMinutes = resetReminderMinutes
        self.activityNotificationDurationSeconds = activityNotificationDurationSeconds
        self.linkedSessions = linkedSessions
        self.showAccountLabels = showAccountLabels
        self.launchAtLogin = launchAtLogin
        self.accountDisplayNames = accountDisplayNames
        self.quotaDecimalPlaces = quotaDecimalPlaces
        self.tokenUsageOptions = tokenUsageOptions
        self.automaticResetPingEnabled = automaticResetPingEnabled
        self.automaticPingProviders = automaticPingProviders
        self.automaticRefreshEnabled = automaticRefreshEnabled
        self.notchDisplayStyle = notchDisplayStyle
        self.pingModel = pingModel
        self.fixedModels = fixedModels
    }

}

/// 과거 실행 이력과 앱 설정을 읽기 위한 버전 2 호환 자료형
public struct AppConfigurationDocument: Codable, Equatable, Sendable {
    public var schemaVersion = 2
    public var installation: InstallationHistory?
    public var settings: AppPreferencesPayload?
    public var slots: [Slot]? = nil
    public var accountPathsWereRemoved: Bool? = nil

    package init(
        schemaVersion: Int = 2,
        installation: InstallationHistory? = nil,
        settings: AppPreferencesPayload? = nil,
        slots: [Slot]? = nil,
        accountPathsWereRemoved: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.installation = installation
        self.settings = settings
        self.slots = slots
        self.accountPathsWereRemoved = accountPathsWereRemoved
    }

}


@MainActor public protocol SettingsRepository: AnyObject {
    var isStagingUpdate: Bool { get }
    var exists: Bool { get }
    func read() throws -> AppConfigurationDocument?
    func saveV3(settings: AppPreferencesPayload, history: InstallationHistory, removed: Bool, slots: [Slot]) throws
}
public extension SettingsRepository {
    var isStagingUpdate: Bool { false }
}
public protocol QuotaSnapshotRepository: Sendable {
    func configure(slots: [Slot])
    func save(_ snapshots: [String: StoredQuota], now: Date) throws
    func load(now: Date) throws -> [String: StoredQuota]
    func cleanup(registeredPaths: Set<String>, now: Date) throws
    func remove(path: String) throws
}
public protocol TokenUsageRepository: Sendable {
    func save(_ snapshot: AccountTokenUsage, home: String) throws
    func load(home: String, now: Date) throws -> AccountTokenUsage?
    func cleanup(homes: Set<String>, now: Date) throws
    func remove(home: String) throws
}
public enum CachePolicy {
    public static let lifetime: TimeInterval = 14 * 24 * 60 * 60
}
