import QuotaCore
// 목적: 네 계정 모니터의 사용자 설정 로드·정규화·영속화
import Combine
import Foundation

/// 목적: 네 계정 모니터의 사용자 설정 정규화·저장·제공
/// 제한: 인증 파일 읽기 제외
@MainActor
public final class PreferencesStore: ObservableObject {
    /// 기존 설정 이관·호환 로드 및 조회 캐시 저장용 키
    public typealias Keys = PreferenceKeys
    public typealias QuotaSnapshot = StoredQuota
    public static let accountPathCount = SlotLayout.capacity
    /// 기본 표시 계정 ID: C1–C4
    nonisolated public static let stableAccountIDs = ["C1", "C2", "C3", "C4"]
    /// 초기 활성 계정 ID: 전체 계정
    nonisolated public static let defaultEnabledAccountIDs = stableAccountIDs
    /// 초기 계정 표시 순서: C1부터 C4까지
    nonisolated public static let defaultAccountDisplayOrder = stableAccountIDs
    nonisolated public static let defaultActivityNotificationDurationSeconds = 3
    nonisolated public static let minimumActivityNotificationDurationSeconds = 1
    nonisolated public static let maximumActivityNotificationDurationSeconds = 10

    @Published public private(set) var tokenUsageOptions: TokenUsageOptions
    @Published public private(set) var tokenHistoryError: String?
    @Published public private(set) var refreshIntervalMinutes: Int
    /// 초기화 사전 알림 시점; 0은 사전 알림만 해제
    @Published public private(set) var resetReminderMinutes: Int
    /// 초기화 감지 이후 최소 Ping 자동 전송 여부; 기본 미사용
    @Published public private(set) var automaticResetPingEnabled: Bool
    @Published private var providerPings = ProviderPingPreferences()
    @Published public private(set) var automaticRefreshEnabled: Bool
    public var onAutomaticRefreshChanged: (@MainActor (Bool) -> Void)?
    // Drafts are scoped to a synchronous edit. Only a successful save publishes slots.
    private var draftPaths: [String]?
    private var draftNames: [String: String]?
    private var draftEnabled: [String]?
    private var draftOrder: [String]?
    public private(set) var accountPaths: [String] {
        get { draftPaths ?? slots.map(\.path) }
        set { draftPaths = newValue }
    }
    public private(set) var accountDisplayNames: [String: String] {
        get {
            if let draftNames { return draftNames }
            var names = [String: String]()
            for slot in slots {
                let id = "C\(slot.index)"
                if let connection = slot.connection { names[id] = connection.displayName }
                else { names[id] = committedBundle?.settings.accountDisplayNames?[id] }
            }
            return names
        }
        set { draftNames = newValue }
    }
    public private(set) var enabledAccountIDs: [String] {
        get {
            if let draftEnabled { return draftEnabled }
            let order = committedBundle?.settings.enabledAccountIDs ?? Self.defaultEnabledAccountIDs
            return order.filter { id in
                slots.first { "C\($0.index)" == id }?.connection?.isVisible ?? true
            }
        }
        set { draftEnabled = newValue }
    }
    public private(set) var accountDisplayOrder: [String] {
        get { draftOrder ?? committedBundle?.settings.accountDisplayOrder ?? Self.defaultAccountDisplayOrder }
        set { draftOrder = newValue }
    }

    private func endSlotEdit() {
        draftPaths = nil
        draftNames = nil
        draftEnabled = nil
        draftOrder = nil
    }

    @Published public private(set) var launchAtLogin: Bool
    @Published public private(set) var quotaDecimalPlaces: [String: Int] = [:]
    @Published public private(set) var notchDisplayStyle: NotchDisplayStyle
    @Published public private(set) var linkedSessions: Bool
    @Published public private(set) var showAccountLabels: Bool
    @Published public private(set) var activityNotificationDurationSeconds: Int
    @Published public private(set) var persistenceError: String?
    /// 자동 전송 선택의 저장 성공 이후에만 예약·권한 동작 연결
    public var onAutomaticResetPingChanged: (@MainActor (Bool) -> Void)?

    @Published public private(set) var pingModel = PingModelSelection.automatic
    public func pingModel(for provider: ProviderID) -> PingModelSelection {
        provider.usesLegacyPingSettings ? pingModel : providerPings.model(for: provider)
    }

    public func updatePingModel(_ value: String) {
        let slug = value.trimmingCharacters(in: .whitespacesAndNewlines)
        updatePingModel(PingModelSelection(identifier: slug), for: .codex)
    }

    @discardableResult
    public func updatePingModel(_ selection: PingModelSelection, for provider: ProviderID) -> Bool {
        guard !settingsLoadFailed, provider.capabilities.windowAnchorPing else { return false }
        if case .fixed(let slug) = selection, !provider.acceptsPingModel(slug) { return false }
        guard selection != pingModel(for: provider) else { return true }
        let previous = pingModel
        let previousProviders = providerPings
        if provider.usesLegacyPingSettings {
            pingModel = selection
        } else {
            let enabled = automaticPingEnabled(for: provider)
            providerPings.update(selection, enabled: enabled, for: provider)
        }
        guard persist() else {
            pingModel = previous
            providerPings = previousProviders
            return false
        }
        return true
    }

    @Published public private(set) var slots: [Slot] = []

    public var connectionIDs: [String: String] {
        Dictionary(uniqueKeysWithValues: slots.compactMap { slot in
            slot.connection.map { ("C\(slot.index)", $0.id.uuidString) }
        })
    }

    private var cacheKeys: [String: String] {
        var result = [String: String]()
        // A path-keyed legacy host can supply its own account configs, including offline paths.
        // The app's v3 database accepts only confirmed UUIDs.
        for slot in slots where !slot.path.isEmpty {
            result[slot.path] = configurationFile == nil ? slot.path : slot.connection?.id.uuidString
        }
        return result
    }
    public var accountConfigs: [AccountConfig] {
        slots.map { slot in
            let id = "C\(slot.index)"
            let position: AccountPosition = slot.index <= SlotLayout.perSide ? .left : .right
            guard let connection = slot.connection else { return .unconfigured(id: id, position: position) }
            return AccountConfig(id: id, home: URL(fileURLWithPath: connection.folderPath),
                                 position: position, provider: connection.provider, connectionID: connection.id)
        }
    }
    public var monitoredAccounts: [AccountConfig] {
        let ids = SlotLayout.monitoredIDs(slots)
        return accountConfigs.filter { config in ids.contains { config.id == "C\($0)" } }
    }

    private let userDefaults: UserDefaults
    private let configurationFile: (any SettingsRepository)?
    private let defaultPaths: [String]
    private let homeDirectory: URL
    private let fileSystem: AccountPathFileSystem
    public private(set) var hasRegisteredAccount = false
    public private(set) var firstAccountRegisteredAt: Date?
    /// 사용자에 의한 전체 삭제와 등록 이력만 남은 설정 불일치의 구분
    public private(set) var accountPathsWereRemoved = false
    /// 시작 시 config.json 부재와 기존 등록 이력 부재를 함께 확인한 최초 실행
    public private(set) var isFirstLaunch = false
    /// 앱 시작 시 기록한 파일 존재 여부; 시작 중 생성 이후에도 동일 값 유지
    public private(set) var configurationFileWasPresentAtLaunch = false
    private var committedBundle: LegacySettingsBundle?
    public private(set) var settingsLoadFailed = false
    public private(set) var accountPathError: String?

    /// 경로·표시·등록 이력의 단일 인코딩 경계
    private struct LegacySettingsBundle: Codable, Equatable {
        var schemaVersion = 1
        var settings: AppPreferencesPayload
        var hasRegisteredAccount: Bool
        var firstAccountRegisteredAt: Date?
        var accountPathsWereRemoved: Bool? = nil
    }

    @Published public private(set) var cacheError: String?
    private var cacheMigrationError: String?
    private var cacheCleanupError: String?
    private var cacheWriteErrors = [String: String]()
    public var cacheRetryTitle: String {
        if needsCacheRestore { return "캐시 복원 재시도" }
        return cacheWriteErrors.isEmpty ? "캐시 정리 재시도" : "캐시 저장 재시도"
    }
    @Published public private(set) var restoringCache = false
    @Published public private(set) var retryingCache = false
    private var restoreAfterConfirmation = false
    public var needsCacheRestore: Bool { cacheMigrationError != nil }
    public var hasPendingConnections: Bool { slots.contains { $0.pendingPath != nil } }
    private let repository: (any QuotaSnapshotRepository)?
    private var quotaStore: (any QuotaSnapshotRepository)? {
        configurationFile?.isStagingUpdate == true ? nil : repository
    }
    private var deferredBundle: Data?
    @Published package private(set) var deferredMigration = false
    private var cacheTaskID = 0
    private var cacheTask: Task<Void, Never>?
    private var modifiedCachePaths = Set<String>()
    public var onQuotaSnapshotsRestored: (@MainActor () -> Void)?
    private var quotaSnapshotsStorage: [String: QuotaSnapshot]

    /// 목적: 설정값 로드, 기본값 병합, 비정규 저장값 정리
    public let services: DashboardServices

    public init(
        services: DashboardServices = DashboardServices(),
        userDefaults: UserDefaults = .standard,
        defaultPaths: [String]? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileSystem: AccountPathFileSystem = .live,
        configurationFile: (any SettingsRepository)? = nil,
        quotaStore: (any QuotaSnapshotRepository)? = nil
    ) {
        self.services = services
        self.userDefaults = userDefaults
        self.configurationFile = configurationFile
        self.configurationFileWasPresentAtLaunch = configurationFile?.exists ?? true
        self.repository = quotaStore
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.fileSystem = fileSystem
        let requestedDefaults = defaultPaths ?? Array(repeating: "", count: Self.accountPathCount)
        self.defaultPaths = Self.normalizedDefaultPaths(requestedDefaults, homeDirectory: self.homeDirectory)

        var savedSettings: AppPreferencesPayload?
        var bundle: LegacySettingsBundle?
        var loadError: String?
        do {
            let file = try configurationFile?.read()
            if let file, file.schemaVersion == 3 {
                savedSettings = file.settings
                slots = file.slots ?? []
                hasRegisteredAccount = file.installation?.hasRegisteredAccount ?? false
                firstAccountRegisteredAt = file.installation?.firstAccountRegisteredAt
                accountPathsWereRemoved = file.accountPathsWereRemoved == true
            } else if let raw = userDefaults.object(forKey: Keys.settingsBundle) {
                guard let data = raw as? Data else { throw CocoaError(.coderReadCorrupt) }
                let loaded = try JSONDecoder().decode(LegacySettingsBundle.self, from: data)
                guard loaded.schemaVersion == 1, loaded.settings.accountPaths.count == Self.accountPathCount,
                      loaded.hasRegisteredAccount || loaded.firstAccountRegisteredAt == nil,
                      loaded.hasRegisteredAccount || !loaded.settings.accountPaths.contains(where: { !$0.isEmpty }),
                      loaded.accountPathsWereRemoved != true || (loaded.hasRegisteredAccount && loaded.settings.accountPaths.allSatisfy({ $0.isEmpty })),
                      loaded.firstAccountRegisteredAt.map({ $0.timeIntervalSince1970.isFinite }) ?? true
                else { throw CocoaError(.coderReadCorrupt) }
                bundle = loaded
                savedSettings = loaded.settings
            } else if let document = file {
                savedSettings = document.settings
                self.hasRegisteredAccount = document.installation?.hasRegisteredAccount ?? false
                self.firstAccountRegisteredAt = document.installation?.firstAccountRegisteredAt
                self.accountPathsWereRemoved = document.accountPathsWereRemoved == true
                guard self.hasRegisteredAccount || self.firstAccountRegisteredAt == nil,
                      !accountPathsWereRemoved || (hasRegisteredAccount && document.settings?.accountPaths.contains(where: { !$0.isEmpty }) != true) else {
                    throw CocoaError(.coderReadCorrupt)
                }
            }
        } catch { loadError = AppOperationFailure(.settingsRead, "설정을 읽지 못했습니다. 원본을 보존했습니다.", underlying: error).localizedDescription }
        self.settingsLoadFailed = loadError != nil
        self.persistenceError = loadError
        self.committedBundle = bundle
        if let bundle {
            self.hasRegisteredAccount = bundle.hasRegisteredAccount
            self.firstAccountRegisteredAt = bundle.firstAccountRegisteredAt
            self.accountPathsWereRemoved = bundle.accountPathsWereRemoved == true
            // 파일 선행 저장 직후 중단된 경우에도 완료 이력의 false 회귀 방지
            if let history = try? configurationFile?.read()?.installation,
               history.hasRegisteredAccount {
                self.hasRegisteredAccount = true
                if self.firstAccountRegisteredAt == nil {
                    self.firstAccountRegisteredAt = history.firstAccountRegisteredAt
                }
            }
        }
        if let savedSettings, savedSettings.accountPaths.count != Self.accountPathCount {
            loadError = AppErrorCode.settingsRead.message("계정 경로 설정이 손상되었습니다. 원본을 보존했습니다.")
            settingsLoadFailed = true
            persistenceError = loadError
        }
        let invalidLegacyModel: Bool
        if case .fixed(let slug) = savedSettings?.pingModel {
            invalidLegacyModel = !ProviderID.codex.acceptsPingModel(slug)
        } else {
            invalidLegacyModel = false
        }
        if !invalidLegacyModel { pingModel = savedSettings?.pingModel ?? .automatic }
        if loadError == nil {
            providerPings = ProviderPingPreferences(savedSettings)
            quotaDecimalPlaces = (savedSettings?.quotaDecimalPlaces ?? [:]).filter {
                Self.stableAccountIDs.contains($0.key) && (1...2).contains($0.value)
            }
        }
        let values = savedSettings?.preferenceValues
        let readSetting: (String) -> Any? = { key in
            if loadError != nil { return nil }
            if let values { return values[key] }
            return userDefaults.object(forKey: key)
        }

        self.tokenUsageOptions = readSetting(Keys.tokenUsageOptions) as? TokenUsageOptions ?? TokenUsageOptions()

        let rawInterval = readSetting(Keys.refreshIntervalMinutes)
        let persistedInterval = rawInterval as? Int
        let normalizedInterval = RefreshService.normalizedIntervalMinutes(persistedInterval ?? 5)
        self.refreshIntervalMinutes = normalizedInterval
        self.resetReminderMinutes = Self.normalizedResetReminderMinutes(
            readSetting(Keys.resetReminderMinutes) as? Int ?? 5
        )
        self.automaticResetPingEnabled = !invalidLegacyModel && (readSetting(Keys.automaticResetPingEnabled) as? Bool ?? false)
        self.automaticRefreshEnabled = readSetting(Keys.automaticRefreshEnabled) as? Bool ?? true

        let rawPaths = readSetting(Keys.accountPaths)
        let persistedPaths = rawPaths as? [String]
        let normalizedPathResult = Self.normalizedPathResult(
            persistedPaths,
            defaults: self.defaultPaths,
            homeDirectory: self.homeDirectory
        )
        self.draftPaths = normalizedPathResult.values
        if bundle == nil && loadError == nil && normalizedPathResult.values.contains(where: { !$0.isEmpty }) {
            self.hasRegisteredAccount = true
        }

        let rawEnabledAccountIDs = readSetting(Keys.enabledAccountIDs)
        let persistedEnabledAccountIDs = rawEnabledAccountIDs as? [String]
        self.draftEnabled = Self.normalizedAccountIDs(persistedEnabledAccountIDs)
        let rawAccountDisplayOrder = readSetting(Keys.accountDisplayOrder)
        let persistedAccountDisplayOrder = rawAccountDisplayOrder as? [String]
        self.draftOrder = Self.normalizedAccountDisplayOrder(persistedAccountDisplayOrder)
        self.draftNames = Self.normalizedAccountDisplayNames(
            readSetting(Keys.accountDisplayNames) as? [String: String] ?? [:]
        )

        let rawLaunchAtLogin = readSetting(Keys.launchAtLogin)
        self.launchAtLogin = rawLaunchAtLogin as? Bool ?? false
        self.linkedSessions = readSetting(Keys.linkedSessions) as? Bool ?? false
        let rawShowAccountLabels = readSetting(Keys.showAccountLabels)
        let persistedShowAccountLabels = rawShowAccountLabels as? Bool
        self.showAccountLabels = persistedShowAccountLabels ?? false
        self.notchDisplayStyle = NotchDisplayStyle(rawValue: readSetting(Keys.notchDisplayStyle) as? String ?? "") ?? .ring
        let rawActivityDuration = readSetting(Keys.activityNotificationDurationSeconds)
        let persistedActivityDuration = rawActivityDuration as? Int
        self.activityNotificationDurationSeconds = Self.normalizedActivityNotificationDurationSeconds(
            persistedActivityDuration ?? Self.defaultActivityNotificationDurationSeconds
        )
        let rawQuotaSnapshots = userDefaults.data(forKey: Keys.lastSuccessfulQuotaSnapshots)
        self.quotaSnapshotsStorage = Self.decodedQuotaSnapshots(rawQuotaSnapshots, homeDirectory: self.homeDirectory)

        isFirstLaunch = !configurationFileWasPresentAtLaunch && !hasRegisteredAccount && !hasRegisteredAccounts
        slots = SettingsMigrator.slots(for: currentPayload, previous: slots,
            validator: AccountPathValidator(homeDirectory: self.homeDirectory, fileSystem: fileSystem),
            defaultProvider: configurationFile == nil && defaultPaths != nil ? .codex : nil)
        if loadError == nil, persist(), configurationFile != nil || bundle != nil {
            deferredMigration = configurationFile?.isStagingUpdate == true
            if configurationFile != nil && bundle != nil { deferredBundle = userDefaults.data(forKey: Keys.settingsBundle) }
            if !deferredMigration { finishDefaultsMigration() }
        }
        if configurationFile != nil {
            quotaSnapshotsStorage = quotaSnapshotsStorage.filter { path, value in
                matchesConnection(path: path, snapshot: value)
            }
        }
        restoreQuotaSnapshots()
    }

    private func finishDefaultsMigration() {
        if let legacy = deferredBundle, userDefaults.data(forKey: Keys.settingsBundle) == legacy {
            userDefaults.set(legacy, forKey: Keys.settingsBundle + ".backup")
            userDefaults.removeObject(forKey: Keys.settingsBundle)
        }
        deferredBundle = nil
        for key in PreferenceKeys.legacySettings {
            userDefaults.removeObject(forKey: key)
        }
    }

    /// Settings are durable now. Only this point may discard legacy defaults or initialize the UUID database.
    package func completeUpdateMigration() throws {
        guard deferredMigration, configurationFile?.isStagingUpdate == false,
              !settingsLoadFailed, persistenceError == nil else { throw CocoaError(.fileWriteUnknown) }
        defer { deferredMigration = false }
        finishDefaultsMigration()
        configureDataStores(for: slots)
        restoreQuotaSnapshots()
    }

    private func configureDataStores(for committedSlots: [Slot]) {
        guard configurationFile?.isStagingUpdate != true else { return }
        quotaStore?.configure(slots: committedSlots)
        services.probes.configure(slots: committedSlots)
    }

    private func matchesConnection(path: String, snapshot: QuotaSnapshot) -> Bool {
        guard let connection = slots.compactMap(\.connection).first(where: { $0.folderPath == path }) else { return false }
        return connection.provider == (snapshot.provider ?? .codex)
    }

    public func retryCacheOperation() {
        guard !restoringCache, !retryingCache, !settingsLoadFailed, persistenceError == nil, let quotaStore else { return }
        retryingCache = true
        for (path, key) in cacheKeys where cacheWriteErrors[key] != nil {
            if let value = quotaSnapshotsStorage[path] {
                enqueueCacheWrite(key: key) { try quotaStore.save([key: value], now: Date()) }
            } else {
                enqueueCacheWrite(key: key) { try quotaStore.remove(path: key) }
            }
        }
        if needsCacheRestore { restoreQuotaSnapshots() }
        else { cleanupQuotaSnapshots() }
        Task { [weak self] in
            await self?.waitForCacheIO()
            self?.retryingCache = false
        }
    }

    private func restoreQuotaSnapshots() {
        guard let quotaStore, !settingsLoadFailed, persistenceError == nil, !restoringCache else { return }
        restoringCache = true
        let keys = cacheKeys
        let raw = userDefaults.data(forKey: Keys.lastSuccessfulQuotaSnapshots)
        let source = Self.decodedQuotaSnapshots(raw, homeDirectory: homeDirectory)
        let legacy = Dictionary(uniqueKeysWithValues: source.compactMap { path, value -> (String, QuotaSnapshot)? in
            guard let key = keys[path], !modifiedCachePaths.contains(path),
                  configurationFile == nil || matchesConnection(path: path, snapshot: value) else { return nil }
            return (key, value)
        })
        let previous = cacheTask
        cacheTaskID += 1
        cacheTask = Task { [weak self] in
            await previous?.value
            defer {
                self?.restoringCache = false
                if self?.restoreAfterConfirmation == true {
                    self?.restoreAfterConfirmation = false
                    self?.restoreQuotaSnapshots()
                }
            }
            do {
                let (restored, readable) = try await DatabaseWorkQueue.perform {
                    let readable = raw.map { (try? JSONDecoder().decode([String: QuotaSnapshot].self, from: $0)) != nil } ?? true
                    let existing = try quotaStore.load(now: Date())
                    let missing = legacy.filter { existing[$0.key] == nil && !$0.key.isEmpty }
                    if !missing.isEmpty { try quotaStore.save(missing, now: Date()) }
                    let loaded = try quotaStore.load(now: Date())
                    guard missing.allSatisfy({ loaded[$0.key] == $0.value ||
                        ($0.value.lastUpdated ?? Date()).addingTimeInterval(CachePolicy.lifetime) <= Date() })
                    else { throw CocoaError(.fileReadCorruptFile) }
                    return (loaded, readable)
                }
                guard let self else { return }
                for (path, key) in keys where !self.modifiedCachePaths.contains(path) && self.cacheKeys[path] == key {
                    guard let snapshot = restored[key],
                          self.configurationFile == nil || self.matchesConnection(path: path, snapshot: snapshot) else { continue }
                    self.quotaSnapshotsStorage[path] = snapshot
                }
                if readable, let raw, self.userDefaults.data(forKey: Keys.lastSuccessfulQuotaSnapshots) == raw,
                   self.cacheKeys == keys, !self.hasPendingConnections,
                   self.committedBundle != nil || self.configurationFile != nil {
                    self.userDefaults.removeObject(forKey: Keys.lastSuccessfulQuotaSnapshots)
                }
                self.cacheMigrationError = readable ? nil : AppErrorCode.quotaCacheRead.message(
                    "이전 캐시를 읽지 못해 원본을 보존했습니다. 복원 가능한 저장 자료만 표시합니다.")
                self.publishCacheError()
                self.cleanupQuotaSnapshots()
                self.onQuotaSnapshotsRestored?()
            } catch {
                self?.cacheMigrationError = AppOperationFailure(.quotaCacheRead, "할당량 캐시를 복원하지 못했습니다.", underlying: error).localizedDescription
                self?.cacheError = self?.cacheMigrationError
            }
        }
    }

    /// 계정 표시 활성화 여부와 독립적인 등록 경로 존재 여부
    public var hasRegisteredAccounts: Bool { accountPaths.contains { !$0.isEmpty } }

    /// 실제 경로가 없는 등록 완료 이력의 복구 필요 여부
    public var needsAccountRecovery: Bool {
        hasRegisteredAccount && !hasRegisteredAccounts && !accountPathsWereRemoved
    }

    /// 최초 미등록·설정 불일치의 가이드 표시와 명시적 전체 삭제 이후 자동 표시 방지
    public var requiresAccountSetup: Bool {
        !hasRegisteredAccounts && !accountPathsWereRemoved
    }

    /// Compatibility alias for settings views that use the shorter name.
    public var intervalMinutes: Int { refreshIntervalMinutes }

    /// Compatibility alias for hosts that refer to persisted homes as paths.
    public var paths: [String] { accountPaths }

    /// 슬롯 ID 대신 정규화 경로로 구분한 정상 할당량의 메모리 사본
    public var lastSuccessfulQuotaSnapshots: [String: QuotaSnapshot] {
        quotaSnapshotsStorage
    }

    public func quotaSnapshot(for accountPath: String) -> QuotaSnapshot? {
        let normalizedPath = normalizedAccountPath(accountPath)
        guard !normalizedPath.isEmpty else { return nil }
        return quotaSnapshotsStorage[normalizedPath]
    }

    public func quotaSnapshot(for accountPath: URL) -> QuotaSnapshot? {
        quotaSnapshot(for: accountPath.path)
    }

    /// Records only the quota fields needed for a loading/error placeholder.
    /// Invalid or empty paths are ignored rather than creating an unscoped
    /// snapshot entry.
    public func updateQuotaSnapshot(for accountPath: String, snapshot: QuotaSnapshot) {
        let normalizedPath = normalizedAccountPath(accountPath)
        guard !normalizedPath.isEmpty else { return }
        quotaSnapshotsStorage[normalizedPath] = snapshot
        modifiedCachePaths.insert(normalizedPath)
        if !settingsLoadFailed, persistenceError == nil, let quotaStore, let key = cacheKeys[normalizedPath] {
            enqueueCacheWrite(key: key) { try quotaStore.save([key: snapshot], now: Date()) }
        }
        cleanupQuotaSnapshots()
    }

    public func updateQuotaSnapshot(for accountPath: URL, snapshot: QuotaSnapshot) {
        updateQuotaSnapshot(for: accountPath.path, snapshot: snapshot)
    }

    public func removeQuotaSnapshot(for accountPath: String) {
        let normalizedPath = normalizedAccountPath(accountPath)
        guard !normalizedPath.isEmpty else { return }
        quotaSnapshotsStorage.removeValue(forKey: normalizedPath)
        modifiedCachePaths.insert(normalizedPath)
        if !settingsLoadFailed, persistenceError == nil, let quotaStore, let key = cacheKeys[normalizedPath] { enqueueCacheWrite(key: key) { try quotaStore.remove(path: key) } }
    }

    public func removeQuotaSnapshot(for accountPath: URL) {
        removeQuotaSnapshot(for: accountPath.path)
    }

    /// 설정과 독립적인 할당량 정리 오류 기록 및 재시도
    public func cleanupQuotaSnapshots(now: Date = Date()) {
        guard !settingsLoadFailed, persistenceError == nil, let quotaStore else { return }
        let paths = Set(accountPaths.filter { !$0.isEmpty })
        quotaSnapshotsStorage = quotaSnapshotsStorage.filter {
            paths.contains($0.key) && ($0.value.lastUpdated ?? now).addingTimeInterval(CachePolicy.lifetime) > now
        }
        let keys = Set(cacheKeys.values)
        enqueueCacheWrite { try quotaStore.cleanup(registeredPaths: keys, now: now) }
    }

    /// 순서가 필요한 캐시 쓰기의 직렬 실행과 오류 전달
    private func enqueueCacheWrite(key: String? = nil, _ operation: @escaping @Sendable () throws -> Void) {
        let previous = cacheTask
        cacheTaskID += 1
        cacheTask = Task { [weak self] in
            await previous?.value
            do {
                try await DatabaseWorkQueue.perform(operation)
                if let key { self?.cacheWriteErrors[key] = nil }
                else { self?.cacheCleanupError = nil }
            } catch {
                let message = AppOperationFailure(.quotaCacheWrite, "할당량 캐시 저장·정리에 실패했습니다.", underlying: error).localizedDescription
                if let key { self?.cacheWriteErrors[key] = message }
                else { self?.cacheCleanupError = message }
            }
            self?.publishCacheError()
        }
    }

    private func publishCacheError() {
        let registered = Set(cacheKeys.values)
        cacheWriteErrors = cacheWriteErrors.filter { registered.contains($0.key) }
        cacheError = cacheMigrationError ?? cacheWriteErrors.values.first ?? cacheCleanupError
    }

    /// 시작 복원·직렬 저장 완료의 테스트 및 종료 대기 경계
    public func waitForCacheIO() async {
        while let task = cacheTask {
            let id = cacheTaskID
            await task.value
            if id == cacheTaskID { return }
        }
    }

    /// Returns the normalized representation used as a snapshot key.
    public func normalizedAccountPath(_ path: String) -> String {
        Self.normalizedAccountPath(path, homeDirectory: homeDirectory)
    }

    public func normalizedAccountPath(_ path: URL) -> String {
        normalizedAccountPath(path.path)
    }

    /// Validates one account path using the same injected filesystem policy as
    /// persistence. Empty paths are accepted as unconfigured.
    public func validateAccountPath(_ path: String) -> AccountPathValidation {
        AccountConfig.validatePath(
            path,
            homeDirectory: homeDirectory,
            fileSystem: fileSystem
        )
    }

    public func validateAccountPath(_ path: URL) -> AccountPathValidation {
        validateAccountPath(path.path)
    }

    public static func validateAccountPath(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileSystem: AccountPathFileSystem = .live
    ) -> AccountPathValidation {
        AccountConfig.validatePath(
            path,
            homeDirectory: homeDirectory,
            fileSystem: fileSystem
        )
    }

    public static func normalizedAccountPath(
        _ path: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        canonicalPath(path, homeDirectory: homeDirectory.standardizedFileURL)
    }

    /// Stores the shared bounded interval; non-positive values become the
    /// five-minute default and values above the maximum clamp before being
    /// published and persisted.
    public func updateRefreshInterval(minutes: Int) {
        guard !settingsLoadFailed else { return }
        refreshIntervalMinutes = RefreshService.normalizedIntervalMinutes(minutes)
        persist()
    }

    /// 사전 알림 시점 저장; 도달 시각 재조회와 알림은 별도 유지
    @discardableResult
    public func updateResetReminder(minutes: Int) -> Bool {
        guard !settingsLoadFailed else { return false }
        resetReminderMinutes = Self.normalizedResetReminderMinutes(minutes)
        return persist()
    }

    /// 자동 Ping 선택의 영속 저장 및 저장 실패 시 기존 설정 복원
    public func updateAutomaticResetPing(_ enabled: Bool) {
        guard !settingsLoadFailed else { return }
        let previous = automaticResetPingEnabled
        automaticResetPingEnabled = enabled
        guard persist() else { automaticResetPingEnabled = previous; return }
        if previous != automaticResetPingEnabled {
            onAutomaticResetPingChanged?(automaticResetPingEnabled)
        }
    }

    /// A pre-existing opt-in for the configurable model must not authorize another provider.
    public func automaticPingEnabled(for provider: ProviderID) -> Bool {
        guard provider.capabilities.windowAnchorPing else { return false }
        return provider.usesLegacyPingSettings ? automaticResetPingEnabled : providerPings.enabled(for: provider)
    }

    public func updateAutomaticResetPing(_ enabled: Bool, for provider: ProviderID) {
        guard !settingsLoadFailed, provider.capabilities.windowAnchorPing else { return }
        if provider.usesLegacyPingSettings { return updateAutomaticResetPing(enabled) }
        guard automaticPingEnabled(for: provider) != enabled else { return }
        let previous = providerPings
        let selection = providerPings.model(for: provider)
        providerPings.update(selection, enabled: enabled, for: provider)
        guard persist() else { providerPings = previous; return }
        onAutomaticResetPingChanged?(enabled)
    }

    /// 주기 조회 선택 저장 성공 후 실제 타이머 시작·중지 연결
    public func updateAutomaticRefresh(_ enabled: Bool) {
        guard !settingsLoadFailed else { return }
        let previous = automaticRefreshEnabled
        automaticRefreshEnabled = enabled
        guard persist() else { return }
        if previous != automaticRefreshEnabled { onAutomaticRefreshChanged?(automaticRefreshEnabled) }
    }

    /// 사전 알림 선택값의 허용 범위 정규화
    nonisolated public static func normalizedResetReminderMinutes(_ minutes: Int) -> Int {
        [0, 3, 5, 10].contains(minutes) ? minutes : 5
    }

    private static let providerConflict = "이미 다른 서비스로 연결한 폴더입니다. 기존 연결을 해제한 뒤 다시 선택해 주세요."

    public func duplicatePathError(_ paths: [String]) -> String? {
        var seen = Set<String>()
        for path in paths.map({ normalizedAccountPath($0) }) where !path.isEmpty {
            guard seen.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().path).inserted else {
                return "이미 다른 슬롯에 연결된 폴더입니다."
            }
        }
        return nil
    }

    /// 최초 연결 확인 후 경로·표시·등록 이력을 동일 묶음으로 반영
    @discardableResult
    public func registerAccountPaths(_ paths: [String], enabledIDs: [String]? = nil, now: Date = Date(), choices: [String: AccountProvider] = [:]) -> Bool {
        accountPathError = nil
        guard !settingsLoadFailed, paths.count == Self.accountPathCount,
              now.timeIntervalSince1970.isFinite else { return false }
        let normalized = paths.map { normalizedAccountPath($0) }
        guard normalized.contains(where: { !$0.isEmpty }) else { return false }
        for (index, path) in normalized.enumerated() where path != accountPaths[index] {
            let validation = validateAccountPath(path)
            guard validation == .valid || validation == .empty else {
                accountPathError = validation.userMessage ?? "계정 경로를 확인해 주세요."
                return false
            }
        }
        if let error = duplicatePathError(normalized) {
            accountPathError = error
            return false
        }
        var providers = [String: AccountProvider]()
        for (index, path) in normalized.enumerated() where !path.isEmpty {
            let confirming = slots[index].pendingPath == path && choices[path] != nil
            guard path != accountPaths[index] || confirming else {
                if let choice = choices[path], choice != slots[index].connection?.provider {
                    accountPathError = Self.providerConflict
                    return false
                }
                continue
            }
            guard validateAccountPath(path) == .valid else {
                accountPathError = "연결할 폴더에 접근할 수 없습니다."
                return false
            }
            let matches = ProviderRegistry.detect(URL(fileURLWithPath: path))
            guard let provider = choices[path] ?? (matches.count == 1 ? matches.first : nil),
                  matches.contains(provider) else {
                accountPathError = matches.isEmpty ? "지원하지 않는 폴더입니다." : "연결할 서비스를 선택해 주세요."
                return false
            }
            providers[path] = provider
        }
        let previous = currentPayload
        let previousRegistered = hasRegisteredAccount
        let previousDate = firstAccountRegisteredAt
        let previousRemoved = accountPathsWereRemoved
        for index in normalized.indices where !accountPaths[index].isEmpty && normalized[index] != accountPaths[index] {
            accountDisplayNames[Self.stableAccountIDs[index]] = nil
        }
        accountPaths = normalized
        accountPathsWereRemoved = false
        if let enabledIDs { enabledAccountIDs = Self.normalizedAccountIDs(enabledIDs) }
        if !hasRegisteredAccount {
            hasRegisteredAccount = true
            firstAccountRegisteredAt = now
        }
        guard persist(choices: providers) else {
            restore(previous)
            if committedBundle != nil { endSlotEdit() }
            hasRegisteredAccount = previousRegistered
            firstAccountRegisteredAt = previousDate
            accountPathsWereRemoved = previousRemoved
            return false
        }
        return true
    }

    /// 기존 계정 보존 및 동일 폴더 재연결 시 슬롯 재사용과 표시 활성화
    public func registerAccount(path: String, now: Date = Date(), provider: AccountProvider? = nil) -> String? {
        accountPathError = nil
        guard !settingsLoadFailed else { return nil }
        let normalized = normalizedAccountPath(path)
        guard validateAccountPath(normalized) == .valid else {
            accountPathError = AppErrorCode.accountPathMissing.message("연결할 계정 폴더를 다시 확인해 주세요.")
            return nil
        }
        let resolved = URL(fileURLWithPath: normalized).resolvingSymlinksInPath().path
        let existing = accountPaths.firstIndex { path in
            !path.isEmpty && URL(fileURLWithPath: path).resolvingSymlinksInPath().path == resolved
        }
        if let existing, let provider, let saved = slots[existing].connection?.provider, saved != provider {
            accountPathError = Self.providerConflict
            return nil
        }
        guard let index = existing ?? accountPaths.firstIndex(of: "") else {
            accountPathError = AppErrorCode.accountLimit.message("최대 4개 계정까지 연결할 수 있습니다. 설정에서 기존 계정을 정리해 주세요.")
            return nil
        }
        var paths = accountPaths
        if existing == nil { paths[index] = normalized }
        var choices: [String: AccountProvider] = [:]
        if slots[index].pendingPath != nil {
            let matches = ProviderRegistry.detect(URL(fileURLWithPath: paths[index]))
            guard let selection = provider ?? (matches.count == 1 ? matches.first : nil) else {
                accountPathError = "연결할 서비스를 선택해 주세요."
                return nil
            }
            choices[paths[index]] = selection
        } else {
            choices[paths[index]] = provider
        }
        let id = Self.stableAccountIDs[index]
        var enabled = enabledAccountIDs
        if !enabled.contains(id) { enabled.append(id) }
        return registerAccountPaths(paths, enabledIDs: enabled, now: now, choices: choices) ? id : nil
    }

    /// 변경된 경로만 검증하고 모든 슬롯을 하나의 설정 묶음으로 반영
    @discardableResult
    public func updateAccountPaths(_ paths: [String]) -> Bool {
        accountPathError = nil
        guard paths.count == Self.accountPathCount, !settingsLoadFailed else { return false }
        let normalized = paths.map { normalizedAccountPath($0) }
        for (index, path) in normalized.enumerated() where path != accountPaths[index] {
            let validation = validateAccountPath(path)
            guard validation == .empty || validation == .valid else {
                accountPathError = validation.userMessage ?? "계정 경로를 확인해 주세요."
                return false
            }
        }
        if normalized.contains(where: { !$0.isEmpty }) { return registerAccountPaths(normalized) }
        let previousRemoved = accountPathsWereRemoved
        let previousPaths = accountPaths
        let previousNames = accountDisplayNames
        for index in accountPaths.indices where !accountPaths[index].isEmpty {
            accountDisplayNames[Self.stableAccountIDs[index]] = nil
        }
        if hasRegisteredAccount { accountPathsWereRemoved = true }
        accountPaths = normalized
        guard persist() else {
            accountDisplayNames = previousNames
            accountPaths = previousPaths
            if committedBundle != nil { endSlotEdit() }
            accountPathsWereRemoved = previousRemoved
            return false
        }
        return true
    }

    /// 목적: 활성 계정 ID를 정규화해 게시·저장
    /// 조건: 빈 배열 허용, 유효한 C1–C4 ID만 유지
    public func updateEnabledAccountIDs(_ ids: [String]) {
        guard !settingsLoadFailed else { return }
        enabledAccountIDs = Self.normalizedAccountIDs(ids)
        persist()
    }

    /// 목적: 계정 표시 순서를 전체 ID 순열로 정규화해 게시·저장
    /// 조건: 누락 ID는 기본 순서대로 뒤에 추가
    public func updateAccountDisplayOrder(_ ids: [String]) {
        guard !settingsLoadFailed else { return }
        accountDisplayOrder = Self.normalizedAccountDisplayOrder(ids)
        persist()
    }

    /// 슬롯별 표시 이름의 정규화·원자적 저장과 실패 시 직전 값 복원
    public func updateAccountDisplayNames(_ names: [String: String]) {
        guard !settingsLoadFailed else { return }
        let previous = accountDisplayNames
        accountDisplayNames = Self.normalizedAccountDisplayNames(names)
        if !persist() { accountDisplayNames = previous; if committedBundle != nil { endSlotEdit() } }
    }

    /// 사용자 이름 또는 기본 슬롯 ID 반환
    public func displayName(for id: String) -> String {
        AccountDisplayName.resolved(accountDisplayNames[id], slotID: id)
    }

    /// 목적: 활성 계정만 저장된 표시 순서로 반환
    /// 반환: 입력 상태 중 활성화된 C1–C4 계정 상태
    public func visibleAccounts(_ states: [AccountSnapshot]) -> [AccountSnapshot] {
        accountDisplayOrder.compactMap { id in
            guard enabledAccountIDs.contains(id) else { return nil }
            return states.first { $0.id == id && $0.status != .notConfigured }
        }
    }

    /// 차트 옵션의 정규화·일괄 저장과 실패 시 이전 설정 복원
    public func updateTokenUsageOptions(_ value: TokenUsageOptions) {
        guard !settingsLoadFailed else { return }
        tokenUsageOptions = TokenUsageOptions(weeklyChartEnabled: value.weeklyChartEnabled,
            chartStyle: value.chartStyle, retentionMonths: value.retentionMonths)
        persist()
    }

    /// 비동기 장기 저장소 오류를 설정 화면에 전달
    public func reportTokenHistoryError(_ message: String?) {
        let coded = message.map { AppErrorCode.tokenHistory.message($0) }
        if tokenHistoryError != coded { tokenHistoryError = coded }
    }

    public func updateLaunchAtLogin(_ enabled: Bool) {
        guard !settingsLoadFailed else { return }
        launchAtLogin = enabled
        persist()
    }

    /// 슬롯의 표시 자릿수만 변경한다. 기본값인 정수 표시는 설정 파일에서 생략한다.
    public func updateQuotaDecimalPlaces(_ places: Int, for slot: String) {
        guard !settingsLoadFailed, Self.stableAccountIDs.contains(slot), (0...2).contains(places),
              quotaDecimalPlaces[slot, default: 0] != places else { return }
        let previous = quotaDecimalPlaces
        quotaDecimalPlaces[slot] = places == 0 ? nil : places
        if !persist() { quotaDecimalPlaces = previous }
    }

    /// 노치 디자인 저장 및 저장 실패 시 기존 설정 복원
    public func updateNotchDisplayStyle(_ style: NotchDisplayStyle) {
        guard !settingsLoadFailed else { return }
        notchDisplayStyle = style
        persist()
    }

    public func updateShowAccountLabels(_ enabled: Bool) {
        guard !settingsLoadFailed else { return }
        showAccountLabels = enabled
        persist()
    }

    public func updateLinkedSessions(_ enabled: Bool) {
        guard !settingsLoadFailed else { return }
        linkedSessions = enabled
        persist()
    }

    public func updateActivityNotificationDuration(seconds: Int) {
        guard !settingsLoadFailed else { return }
        activityNotificationDurationSeconds = Self.normalizedActivityNotificationDurationSeconds(seconds)
        persist()
    }

    /// Commit v3 to the repository. Only hosts without a file repository use the legacy defaults backend.
    @discardableResult
    public func persist(choices: [String: AccountProvider] = [:]) -> Bool {
        guard !settingsLoadFailed else { return false }
        let candidate = LegacySettingsBundle(settings: currentPayload,
            hasRegisteredAccount: hasRegisteredAccount, firstAccountRegisteredAt: firstAccountRegisteredAt,
            accountPathsWereRemoved: accountPathsWereRemoved ? true : nil)
        do {
            let nextSlots = SettingsMigrator.slots(for: candidate.settings, previous: slots, choices: choices,
                validator: AccountPathValidator(homeDirectory: homeDirectory, fileSystem: fileSystem))
            if let configurationFile {
                try configurationFile.saveV3(settings: candidate.settings, history: InstallationHistory(
                    hasRegisteredAccount: candidate.hasRegisteredAccount, firstAccountRegisteredAt: candidate.firstAccountRegisteredAt
                ), removed: accountPathsWereRemoved, slots: nextSlots)
            } else if candidate != committedBundle {
                userDefaults.set(try JSONEncoder().encode(candidate), forKey: Keys.settingsBundle)
            }
            for old in slots.compactMap(\.connection) where !nextSlots.contains(where: { $0.connection?.id == old.id }) {
                removeQuotaSnapshot(for: old.folderPath)
            }
            let resolvedPending = slots.contains { previous in
                previous.pendingPath != nil && nextSlots.contains { $0.index == previous.index && $0.pendingPath == nil }
            }
            configureDataStores(for: nextSlots)
            committedBundle = candidate
            slots = nextSlots
            endSlotEdit()
            persistenceError = nil
            if resolvedPending {
                if restoringCache { restoreAfterConfirmation = true }
                else { restoreQuotaSnapshots() }
            }
            cleanupQuotaSnapshots()
            return true
        } catch {
            if let committedBundle {
                restore(committedBundle.settings)
                endSlotEdit()
                hasRegisteredAccount = committedBundle.hasRegisteredAccount
                firstAccountRegisteredAt = committedBundle.firstAccountRegisteredAt
                accountPathsWereRemoved = committedBundle.accountPathsWereRemoved == true
            }
            persistenceError = AppOperationFailure(.settingsWrite, "설정을 반영하지 못했습니다.", underlying: error).localizedDescription
            return false
        }
    }

    /// 인증정보를 제외한 운영 설정 묶음 구성
    private var currentPayload: AppPreferencesPayload {
        AppPreferencesPayload(accountPaths: accountPaths, enabledAccountIDs: enabledAccountIDs,
            accountDisplayOrder: accountDisplayOrder, refreshIntervalMinutes: refreshIntervalMinutes,
            resetReminderMinutes: resetReminderMinutes,
            activityNotificationDurationSeconds: activityNotificationDurationSeconds,
            linkedSessions: linkedSessions ? true : nil, showAccountLabels: showAccountLabels, launchAtLogin: launchAtLogin,
            accountDisplayNames: accountDisplayNames, quotaDecimalPlaces: quotaDecimalPlaces.isEmpty ? nil : quotaDecimalPlaces,
            tokenUsageOptions: tokenUsageOptions,
            automaticResetPingEnabled: automaticResetPingEnabled,
            automaticPingProviders: providerPings.automaticProviders,
            automaticRefreshEnabled: automaticRefreshEnabled, notchDisplayStyle: notchDisplayStyle.rawValue, pingModel: pingModel,
            fixedModels: providerPings.fixedModels)
    }

    /// 인코딩 실패 시 직전 정상 설정 복원
    private func restore(_ value: AppPreferencesPayload) {
        pingModel = value.pingModel ?? .automatic
        quotaDecimalPlaces = value.quotaDecimalPlaces ?? [:]
        tokenUsageOptions = value.tokenUsageOptions ?? TokenUsageOptions()
        accountPaths = value.accountPaths
        enabledAccountIDs = value.enabledAccountIDs
        accountDisplayOrder = value.accountDisplayOrder
        accountDisplayNames = Self.normalizedAccountDisplayNames(value.accountDisplayNames ?? [:])
        refreshIntervalMinutes = value.refreshIntervalMinutes
        resetReminderMinutes = value.resetReminderMinutes
        automaticResetPingEnabled = value.automaticResetPingEnabled ?? false
        providerPings = ProviderPingPreferences(value)
        automaticRefreshEnabled = value.automaticRefreshEnabled ?? true
        activityNotificationDurationSeconds = value.activityNotificationDurationSeconds
        notchDisplayStyle = NotchDisplayStyle(rawValue: value.notchDisplayStyle ?? "") ?? .ring
        linkedSessions = value.linkedSessions ?? false
        showAccountLabels = value.showAccountLabels
        launchAtLogin = value.launchAtLogin
    }

    nonisolated public static func normalizedActivityNotificationDurationSeconds(_ seconds: Int) -> Int {
        min(
            max(seconds, minimumActivityNotificationDurationSeconds),
            maximumActivityNotificationDurationSeconds
        )
    }

    public static func normalizedPaths(
        _ paths: [String]?,
        defaults: [String],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        normalizedPathResult(paths, defaults: defaults, homeDirectory: homeDirectory).values
    }

    /// 목적: 유효한 계정 ID를 대문자 표준형·중복 없는 배열로 변환
    private static func normalizedAccountIDs(_ ids: [String]?) -> [String] {
        guard let ids else { return defaultEnabledAccountIDs }
        var normalized: [String] = []
        for id in ids {
            let canonical = id.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard stableAccountIDs.contains(canonical), !normalized.contains(canonical) else { continue }
            normalized.append(canonical)
        }
        return normalized
    }

    /// 목적: 활성 계정 ID를 전체 계정의 완전한 표시 순서로 변환
    /// 조건: 중복·알 수 없는 ID 제거 후 누락 ID를 기본 순서로 추가
    private static func normalizedAccountDisplayOrder(_ ids: [String]?) -> [String] {
        guard let ids else { return defaultAccountDisplayOrder }
        var normalized = normalizedAccountIDs(ids)
        let missingIDs = stableAccountIDs.filter { !normalized.contains($0) }
        normalized.append(contentsOf: missingIDs)
        return normalized
    }

    /// 안정된 슬롯 키만 유지하고 빈 표시 이름은 기본값으로 위임
    private static func normalizedAccountDisplayNames(_ names: [String: String]) -> [String: String] {
        stableAccountIDs.reduce(into: [:]) { result, id in
            let value = AccountDisplayName.normalized(names[id] ?? "")
            if !value.isEmpty { result[id] = value }
        }
    }

    private struct PathNormalization: Sendable {
        let values: [String]
        let changed: Bool
    }

    private static func normalizedPathResult(
        _ paths: [String]?,
        defaults: [String],
        homeDirectory: URL
    ) -> PathNormalization {
        let normalizedDefaults = normalizedDefaultPaths(defaults, homeDirectory: homeDirectory)
        guard let paths, paths.count == accountPathCount else {
            return PathNormalization(values: normalizedDefaults, changed: paths != nil)
        }

        let values = paths.enumerated().map { index, value in
            let canonical = canonicalPath(value, homeDirectory: homeDirectory)
            // Empty is a deliberate unconfigured value. Defaults are used
            // only when the entire persisted collection is missing or has an
            // invalid slot count.
            return canonical
        }
        return PathNormalization(values: values, changed: values != paths)
    }

    /// 명시적 기본 경로만 정규화하고 비어 있는 초기 슬롯은 그대로 보존
    private static func normalizedDefaultPaths(_ paths: [String], homeDirectory: URL) -> [String] {
        guard paths.count == accountPathCount else { return Array(repeating: "", count: accountPathCount) }
        return paths.map { canonicalPath($0, homeDirectory: homeDirectory) }
    }

    private static func canonicalPath(_ path: String, homeDirectory: URL) -> String {
        AccountConfig.normalizedPath(path, homeDirectory: homeDirectory)
    }

    private static func decodedQuotaSnapshots(
        _ data: Data?,
        homeDirectory: URL
    ) -> [String: QuotaSnapshot] {
        guard let data,
              let decoded = try? JSONDecoder().decode([String: QuotaSnapshot].self, from: data)
        else {
            return [:]
        }

        return decoded.reduce(into: [:]) { snapshots, entry in
            let normalizedPath = normalizedAccountPath(entry.key, homeDirectory: homeDirectory)
            guard !normalizedPath.isEmpty else { return }
            snapshots[normalizedPath] = entry.value
        }
    }
}
