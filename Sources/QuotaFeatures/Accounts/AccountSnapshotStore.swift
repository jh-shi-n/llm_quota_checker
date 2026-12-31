import QuotaCore
// 목적: 계정별 한도 상태 및 비동기 조회 세대 관리
// 이용처: 앱 한도 새로고침 및 초기화 시각 갱신
// 사용방법: refreshAll 또는 refresh(accountID:forceFresh:) 호출
import Combine
import Foundation

/// The asynchronous seam used by `AccountSnapshotStore` to load one account snapshot.
/// Production callers use `CodexQuotaService.state(for:)`; tests can inject a
/// deterministic loader without touching authentication files or processes.
public typealias AccountStateLoader = @Sendable (AccountConfig) async throws -> AccountSnapshot

/// Main-actor observable state for the four independent Codex accounts.
///
/// Each account has an independent generation plus a configuration revision.
/// Results from an older account refresh or reconfiguration are ignored,
/// preventing a slow request from replacing newer UI state for that account or
/// its siblings.
@MainActor
public final class AccountSnapshotStore: ObservableObject {
    /// 서버 조회 성공과 화면 반영 담당 여부의 분리
    public enum RefreshOutcome: Equatable, Sendable {
        case succeeded(applied: Bool)
        case failed
        case superseded
        case notConfigured

        public var isSuccess: Bool {
            if case .succeeded = self { return true }
            return false
        }
    }

    public static let stableAccountIDs = ["C1", "C2", "C3", "C4"]

    @Published public private(set) var configs: [AccountConfig]
    @Published public private(set) var states: [AccountSnapshot]

    public enum NetworkState: Sendable { case pending, online, offline }
    public private(set) var networkState: NetworkState
    private(set) var networkRevision = 0
    // A request may finish before the queued path change reaches the main actor.
    public var pathIsSatisfied: @MainActor () -> Bool = { true }
    public var canRefresh: Bool { networkState == .online && pathIsSatisfied() && !shuttingDown }

    func acceptsNetworkRevision(_ revision: Int) -> Bool {
        canRefresh && revision == networkRevision && !Task.isCancelled
    }

    /// 최신 정상 결과에서 감지한 조기 리셋 전달; 동일 결과 재조회 시 재통지 제외
    public var onEarlyQuotaReset: (@MainActor (EarlyQuotaReset) -> Void)?

    /// 일반 한도 조회 시작 시 공용 서비스 상태 갱신 요청; 계정별 결과 대기와 분리
    public var onQuotaRefreshStarted: (@MainActor () -> Void)?

    /// 계정 설정 변경에 따른 비동기 결과 격리용 버전
    public var configurationRevision: Int { configRevision }

    private let preferencesStore: PreferencesStore
    package typealias LoginAwareLoader = @Sendable (AccountConfig, @escaping @Sendable (String) async -> Void) async throws -> AccountSnapshot
    private let stateLoader: LoginAwareLoader
    /// 관측 시계 주입용 내부 경계; 기본값은 현재 시각과 시스템 가동 시간
    var observationNow: @MainActor () -> Date = { Date() }
    var observationUptime: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var configRevision = 0
    private var accountGenerations: [String: Int] = [:]
    private var inFlightFetches: [FetchKey: FetchHandle] = [:]
    private var activeFetches: [UUID: FetchHandle] = [:]
    private var shuttingDown = false
    private var initialRestoreTask: Task<Void, Never>?
    private var legacySource: (any LegacySnapshotSource)?
    private var appliedRequestIDs: [String: UUID] = [:]
    private var latestRequestIDs: [String: UUID] = [:]
    private var refreshRecoveryStates: [String: AccountSnapshot] = [:]
    private var observations = ResetObservationTracker()

    public convenience init(
        configs: [AccountConfig] = AccountConfig.defaultAccounts(),
        preferencesStore: PreferencesStore? = nil,
        claudeCacheService: (any LegacySnapshotSource)? = nil,
        networkState: NetworkState = .online,
        stateLoader: @escaping AccountStateLoader = { config in
            AccountSnapshot(id: config.id, status: .notConfigured, provider: config.provider)
        }
    ) {
        self.init(configs: configs, preferencesStore: preferencesStore, claudeCacheService: claudeCacheService,
                  networkState: networkState, loginAwareLoader: { config, _ in try await stateLoader(config) })
    }

    package init(
        configs: [AccountConfig], preferencesStore: PreferencesStore? = nil,
        claudeCacheService: (any LegacySnapshotSource)? = nil, networkState: NetworkState = .online,
        loginAwareLoader: @escaping LoginAwareLoader
    ) {
        let normalized = Self.normalizeConfigs(configs)
        let resolvedPreferencesStore = preferencesStore ?? PreferencesStore()
        self.configs = normalized
        self.preferencesStore = resolvedPreferencesStore
        self.networkState = networkState
        self.states = normalized.map { config in
            Self.initialState(for: config, preferencesStore: resolvedPreferencesStore, network: networkState)
        }
        self.stateLoader = loginAwareLoader
        resolvedPreferencesStore.onQuotaSnapshotsRestored = { [weak self, weak resolvedPreferencesStore] in
            guard let self, let resolvedPreferencesStore else { return }
            self.states = self.states.map { state in
                guard state.isWaitingForRefresh, !state.isRefreshing,
                      let config = self.configs.first(where: { $0.id == state.id }) else { return state }
                var restored = Self.initialState(for: config, preferencesStore: resolvedPreferencesStore, network: self.networkState)
                restored.configurationGeneration = state.configurationGeneration
                return restored
            }
        }
        legacySource = claudeCacheService
        startLegacyRestoreIfNeeded()
    }

    /// Unlike SQLite, the legacy file requires a CLI authentication check.
    private func startLegacyRestoreIfNeeded() {
        guard canRefresh, let legacySource else { return }
        self.legacySource = nil
        let legacyConfigs = configs.filter {
            $0.isConfigured && $0.provider.capabilities.legacyCleanup && legacySource.hasSnapshot(home: $0.home)
        }
        guard !legacyConfigs.isEmpty else { return }
        let network = networkRevision
        initialRestoreTask = Task { [weak self, preferencesStore] in
            await preferencesStore.waitForCacheIO()
            for config in legacyConfigs {
                guard let self, self.acceptsNetworkRevision(network) else { return }
                guard self.configs.contains(config),
                      preferencesStore.quotaSnapshot(for: config.home)?.provider?.capabilities.legacyCleanup != true else { continue }
                let execution = Task.detached { legacySource.readSnapshot(for: config) }
                let restored = await withTaskCancellationHandler { await execution.value } onCancel: { execution.cancel() }
                guard self.acceptsNetworkRevision(network), self.configs.contains(config),
                      restored.status == .normal, restored.lastUpdated != nil,
                      let index = self.states.firstIndex(where: { $0.id == config.id && $0.isWaitingForRefresh }) else { continue }
                self.saveVerifiedSnapshot(restored)
                var initial = Self.initialState(for: config, preferencesStore: preferencesStore, network: self.networkState,
                                                quotaOwnerID: restored.quotaOwnerID)
                initial.configurationGeneration = self.states[index].configurationGeneration
                self.states[index] = initial
            }
        }
    }

    /// Compatibility alias for hosts that call the published snapshots
    /// account states.
    public var accountStates: [AccountSnapshot] { states }

    /// Invalidate outstanding work without changing account generations or writing a new cache entry.
    func setNetworkAvailable(_ available: Bool) {
        let next: NetworkState = available ? .online : .offline
        guard !shuttingDown, networkState != next else { return }
        networkState = next
        networkRevision += 1
        if available {
            for index in states.indices where states[index].offlineReading != nil {
                states[index].offlineReading = nil
            }
            startLegacyRestoreIfNeeded()
            return
        }
        initialRestoreTask?.cancel()
        initialRestoreTask = nil
        for handle in activeFetches.values { handle.task.cancel() }
        inFlightFetches.removeAll()
        latestRequestIDs.removeAll()
        observations = ResetObservationTracker()
        states = states.map { state in
            var retained = refreshRecoveryStates[state.id] ?? state
            guard ![.notConfigured, .loginRequired, .codexNotFound].contains(retained.status),
                  retained.codexUsageAccess?.isBlocked != true else { return retained }
            if retained.isWaitingForRefresh, retained.lastUpdated == nil,
               let config = configs.first(where: { $0.id == retained.id }) {
                retained.offlineReading = Self.offlineReading(for: config, preferencesStore: preferencesStore)
            }
            retained.status = .offline
            retained.resetChanges = []
            retained.isResetVerificationPending = false
            return retained
        }
        refreshRecoveryStates.removeAll()
    }

    /// SQLite 복원·이전 Claude 파일 이관 완료 후 시작 조회 기준 확보
    public func waitForInitialCache() async {
        await initialRestoreTask?.value
        await preferencesStore.waitForCacheIO()
    }

    /// 큰 일정 변경 직후 이전 고정 근거 제거 및 재확인 상태 저장
    public func beginResetVerification(
        expected: AccountSnapshot,
        windows: [EarlyQuotaReset.Window] = [.primary, .secondary], modelIDs: [String] = []
    ) {
        guard let index = verificationIndex(expected) else { return }
        var state = states[index]
        for id in windows.map(\.rawValue) + modelIDs {
            state.observations[id]?.resetVerificationPending = true
            state.observations[id]?.resetObservation = .checking
            state.observations[id]?.resetEvidence = nil
        }
        states[index] = state
        saveVerifiedSnapshot(state)
    }

    /// 취소·실패 후 진행 중 안내 해제; 이전 고정 근거의 부활 제외
    public func endResetVerification(
        expected: AccountSnapshot,
        windows: [EarlyQuotaReset.Window] = [.primary, .secondary], modelIDs: [String] = []
    ) {
        guard let index = verificationIndex(expected, allowLoading: true, allowFailure: true) else { return }
        var state = states[index]
        clearResetVerification(in: &state, windows: windows, modelIDs: modelIDs)
        states[index] = state
        if var recovery = refreshRecoveryStates[expected.id], matchesVerification(recovery, expected: expected) {
            clearResetVerification(in: &recovery, windows: windows, modelIDs: modelIDs)
            refreshRecoveryStates[expected.id] = recovery
        }
    }

    /// 최대 3초 오차 유지 및 조회 경과에 비례한 이동의 고정 오인 차단
    public func finishResetVerification(
        expected: AccountSnapshot,
        comparedTo previous: AccountSnapshot,
        windows: [EarlyQuotaReset.Window] = [.primary, .secondary], modelIDs: [String] = []
    ) {
        guard let index = verificationIndex(expected), previous.acceptsIdentity(of: expected),
              let updated = expected.lastUpdated,
              previous.lastUpdated.map({ updated > $0 }) == true else { return }
        var state = states[index]
        let now = observationNow()
        for id in windows.map(\.rawValue) + modelIDs {
            guard let window = state.observations[id] else { continue }
            // 고정 시각 제공자의 모델 구간은 두 번째 응답의 시각을 그대로 사용한다.
            if modelIDs.contains(id), state.provider.capabilities.resetClock == .fixed { continue }
            let reset = window.resetAt
            let old = previous.observations[id]?.resetAt
            let priorEvidence = previous.observations[id]?.resetEvidence
            let valid = reset.map { $0.timeIntervalSince1970.isFinite && $0 > now } == true
            let delta = reset.flatMap { value in old.map { value.timeIntervalSince($0) } }
            let elapsed = updated.timeIntervalSince(previous.lastUpdated!)
            let followsClock = delta.map { $0 > 0 && abs($0 - elapsed) <= 1 } ?? false
            let trusted = priorEvidence?.matches(reset, now: now) == true
            let stable = valid && delta.map({ abs($0) <= ResetTimeTracker.resetTolerance }) == true
                && (trusted || !followsClock)
            let trackerObservedMoving = window.resetObservation == .movingObserved
            let observation: ResetTimeObservation = stable ? .stableObserved
                : (valid && (followsClock || trackerObservedMoving) ? .movingObserved : .checking)
            let evidence = stable ? ResetTimeEvidence(resetAt: reset!, observedAt: updated) : nil
            state.observations[id]?.resetObservation = observation
            state.observations[id]?.resetEvidence = evidence
        }
        clearResetVerification(in: &state, windows: windows, modelIDs: modelIDs)
        states[index] = state
        ResetObservationTracker.recordObservation(state, previous: previous)
        saveVerifiedSnapshot(state)
    }

    /// 지정 한도의 재확인 상태만 해제
    private func clearResetVerification(in state: inout AccountSnapshot, windows: [EarlyQuotaReset.Window], modelIDs: [String]) {
        for id in windows.map(\.rawValue) + modelIDs {
            state.observations[id]?.resetVerificationPending = false
        }
    }

    /// 대기 중 새 요청·계정 변경으로 교체된 스냅샷의 덮어쓰기 차단
    private func verificationIndex(
        _ expected: AccountSnapshot, allowLoading: Bool = false, allowFailure: Bool = false
    ) -> Int? {
        states.firstIndex {
            matchesVerification($0, expected: expected, allowLoading: allowLoading, allowFailure: allowFailure)
        }
    }

    /// 재확인 대상의 계정·세대·스냅샷 일치 여부 판별
    private func matchesVerification(
        _ state: AccountSnapshot, expected: AccountSnapshot, allowLoading: Bool = false, allowFailure: Bool = false
    ) -> Bool {
        let statusMatches = state.status == .normal || (allowLoading && state.status == .loading)
            || (allowFailure && [.timeout, .error].contains(state.status))
        let identityMatches = state.status == .loading && allowLoading
            ? state.email == expected.email && state.planType == expected.planType
            : state.acceptsIdentity(of: expected)
        return statusMatches && state.id == expected.id && state.configurationGeneration == expected.configurationGeneration
            && identityMatches && state.lastUpdated == expected.lastUpdated
            && state.additionalWindows == expected.additionalWindows
            && state.primaryResetAt == expected.primaryResetAt && state.secondaryResetAt == expected.secondaryResetAt
    }

    private func modelEvidence(_ state: AccountSnapshot) -> [String: ResetTimeEvidence]? {
        var result: [String: ResetTimeEvidence] = [:]
        for window in state.additionalWindows { result[window.id] = state.observations[window.id]?.resetEvidence }
        return result.isEmpty ? nil : result
    }

    /// 정상 한도와 계정 식별 정보를 앱의 연결별 캐시에 저장
    private func saveVerifiedSnapshot(_ state: AccountSnapshot) {
        // A malformed or conflicting bucket is not a verified change to weekly-only.
        guard !state.ambiguousPingQuota else { return }
        if state.provider.capabilities.usesCurrentLogin {
            guard state.email?.isEmpty == false, state.lastUpdated != nil else { return }
        }
        guard let config = configs.first(where: { $0.id == state.id }), state.status == .normal else { return }
        preferencesStore.updateQuotaSnapshot(for: config.home, snapshot: .init(
            usedPercent: state.primaryUsedPercent, remainingPercent: state.primaryRemainingPercent,
            resetAt: state.primaryResetAt, secondaryUsedPercent: state.secondaryUsedPercent,
            secondaryRemainingPercent: state.secondaryRemainingPercent, secondaryResetAt: state.secondaryResetAt,
            primaryWindowMinutes: state.primaryWindowMinutes, secondaryWindowMinutes: state.secondaryWindowMinutes,
            resetCredits: state.resetCredits, lastUpdated: state.lastUpdated, email: state.email, planType: state.planType,
            primaryResetEvidence: state.primaryResetEvidence, secondaryResetEvidence: state.secondaryResetEvidence,
            modelResetEvidence: modelEvidence(state), additionalWindows: state.additionalWindows,
            detailWindows: state.detailWindows.isEmpty ? nil : state.detailWindows, hasNoFixedLimit: state.hasNoFixedLimit,
            provider: state.provider, quotaOwnerID: state.quotaOwnerID))
    }

    /// Only compare this private startup baseline after a live read confirms the same owner.
    func pendingQuotaBaseline(for id: String) -> AccountSnapshot? {
        guard let state = state(for: id), state.status == .loading, state.isWaitingForRefresh,
              state.provider.capabilities.requiresQuotaOwner, state.lastUpdated == nil,
              let config = configs.first(where: { $0.id == id }), config.isConfigured,
              let owner = preferencesStore.quotaSnapshot(for: config.home)?.quotaOwnerID, !owner.isEmpty else { return nil }
        var cached = Self.initialState(for: config, preferencesStore: preferencesStore, network: networkState,
                                       quotaOwnerID: owner)
        cached.configurationGeneration = state.configurationGeneration
        return cached
    }

    /// Stable left-side C1/C2 snapshots for the notch layout.
    public var leftStates: [AccountSnapshot] {
        Self.split(states, side: .left)
    }

    /// Stable right-side C3/C4 snapshots for the notch layout.
    public var rightStates: [AccountSnapshot] {
        Self.split(states, side: .right)
    }

    /// Returns the current snapshot for one stable account identifier.
    public func state(for id: String) -> AccountSnapshot? {
        states.first(where: { $0.id == id })
    }

    /// Refreshes all accounts concurrently. Every account result is applied as
    /// soon as its task finishes, and an individual failure becomes an error
    /// state without cancelling sibling tasks.
    public func refreshAll() async {
        let network = networkRevision
        guard acceptsNetworkRevision(network) else { return }
        await initialRestoreTask?.value
        await preferencesStore.waitForCacheIO()
        guard acceptsNetworkRevision(network) else { return }
        if configs.contains(where: \.isConfigured) { onQuotaRefreshStarted?() }
        let configsSnapshot = configs
        let previousStates = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) })
        var generations: [String: Int] = [:]
        for config in configsSnapshot {
            let generation = (accountGenerations[config.id] ?? 0) + 1
            accountGenerations[config.id] = generation
            generations[config.id] = generation
        }

        states = configsSnapshot.map { config in
            let previous = previousStates[config.id]
            if config.isConfigured, previous?.isRefreshing != true { refreshRecoveryStates[config.id] = previous }
            return Self.loadingState(for: config, previous: previous)
        }

        await withTaskGroup(of: AccountFetchResult.self) { group in
            for config in configsSnapshot {
                guard config.isConfigured else { continue }
                let previous = previousStates[config.id]
                group.addTask {
                    await self.fetchResult(
                        config: config,
                        previous: previous,
                        revision: previous?.configurationGeneration ?? 0,
                        network: network
                    )
                }
            }

            for await result in group {
                guard acceptsNetworkRevision(network), configs.first(where: { $0.id == result.config.id }) == result.config,
                      state(for: result.config.id)?.configurationGeneration == previousStates[result.config.id]?.configurationGeneration,
                      latestRequestIDs[result.config.id] == result.requestID,
                      accountGenerations[result.config.id] == generations[result.config.id]
                else {
                    logQuotaResult(.quotaResultDiscarded, result: result, reason: "superseded")
                    continue
                }
                apply(result)
            }
        }
    }

    /// 단일 계정 갱신 및 최신 정상 결과 반영 여부 반환; forceFresh 지정 시 이전 조회 재사용 방지
    @discardableResult
    public func refresh(accountID id: String, forceFresh: Bool = false) async -> Bool {
        await refreshOutcome(accountID: id, forceFresh: forceFresh).isSuccess
    }

    /// 같은 조회를 공유한 호출은 화면 적용 세대가 달라도 성공 결과 공유
    public func refreshOutcome(accountID id: String, forceFresh: Bool = false) async -> RefreshOutcome {
        let network = networkRevision
        guard acceptsNetworkRevision(network) else { return .superseded }
        await initialRestoreTask?.value
        await preferencesStore.waitForCacheIO()
        guard acceptsNetworkRevision(network) else { return .superseded }
        guard let config = configs.first(where: { $0.id == id }) else { return .notConfigured }

        guard config.isConfigured else {
            states = states.map { state in
                guard state.id == id else { return state }
                var initial = Self.initialState(for: config, preferencesStore: preferencesStore, network: networkState)
                initial.configurationGeneration = state.configurationGeneration
                return initial
            }
            return .notConfigured
        }

        onQuotaRefreshStarted?()
        let revision = state(for: id)?.configurationGeneration ?? 0
        accountGenerations[id, default: 0] += 1
        let previous = state(for: id)
        let recovery = previous?.isRefreshing == true ? (refreshRecoveryStates[id] ?? previous) : previous
        if previous?.isRefreshing != true, let previous { refreshRecoveryStates[id] = previous }
        states = states.map { state in
            guard state.id == id else { return state }
            return Self.loadingState(for: config, previous: previous)
        }

        let result = await fetchResult(
            config: config,
            previous: previous,
            revision: revision,
            network: network,
            forceFresh: forceFresh
        )
        guard acceptsNetworkRevision(network), configs.first(where: { $0.id == id }) == config,
              state(for: id)?.configurationGeneration == revision,
              latestRequestIDs[id] == result.requestID else {
            restoreCancelledRefresh(result: result, previous: recovery, config: config, revision: revision)
            logQuotaResult(.quotaResultDiscarded, result: result, reason: "superseded")
            return .superseded
        }
        let shouldApply = appliedRequestIDs[id] != result.requestID
        if shouldApply { apply(result) }
        return result.state.status == .normal ? .succeeded(applied: shouldApply) : .failed
    }

    /// 현재 요청이 취소된 경우에만 직전 스냅샷 복원
    private func restoreCancelledRefresh(result: AccountFetchResult, previous: AccountSnapshot?, config: AccountConfig, revision: Int) {
        guard Task.isCancelled, !shuttingDown, configs.first(where: { $0.id == config.id }) == config,
              latestRequestIDs[config.id] == result.requestID,
              activeFetches[result.requestID]?.waiters.hasWaiters != true,
              let index = states.firstIndex(where: { $0.id == config.id }),
              states[index].configurationGeneration == revision, states[index].status == .loading,
              let previous, previous.configurationGeneration == revision else { return }
        var restored = refreshRecoveryStates[config.id] ?? previous
        guard restored.configurationGeneration == revision else { return }
        if restored.status == .loading, !restored.isWaitingForRefresh {
            restored.isWaitingForRefresh = true
        }
        states[index] = restored
        refreshRecoveryStates[config.id] = nil
    }

    /// Convenience spelling for callers holding an account configuration.
    public func refresh(_ config: AccountConfig) async {
        await refresh(accountID: config.id)
    }

    /// Replaces account paths/configuration without allowing in-flight results
    /// for the old configuration to overwrite the new one. The four stable IDs
    /// and their left/right order are always retained; omitted IDs fall back to
    /// the default account configuration.
    public func reconfigure(_ newConfigs: [AccountConfig]) {
        configRevision += 1
        let oldStates = Dictionary(uniqueKeysWithValues: states.map { ($0.id, $0) })
        let oldConfigs = Dictionary(uniqueKeysWithValues: configs.map { ($0.id, $0) })
        let normalized = Self.normalizeConfigs(newConfigs)
        for config in normalized where oldConfigs[config.id] != config {
            DiagnosticLogContext.record(.accountReconfigured, accountID: config.id,
                                        fields: [.generation: .integer(configRevision)])
        }
        configs = normalized
        states = normalized.map { config in
            if let previous = oldStates[config.id], oldConfigs[config.id] == config {
                return previous
            }
            for handle in activeFetches.values where handle.accountID == config.id { handle.task.cancel() }
            for key in inFlightFetches.keys where key.id == config.id {
                inFlightFetches[key] = nil
            }
            latestRequestIDs[config.id] = nil
            refreshRecoveryStates[config.id] = nil
            observations.invalidate(config.id)
            var initial = Self.initialState(for: config, preferencesStore: preferencesStore, network: networkState)
            initial.configurationGeneration = (oldStates[config.id]?.configurationGeneration ?? 0) + 1
            return initial
        }
    }

    /// Reconfigures the four homes while preserving the stable side mapping.
    public func reconfigure(paths: [URL]) {
        let defaults = AccountConfig.defaultAccounts()
        let configs = Self.stableAccountIDs.enumerated().map { index, id in
            let home = paths.indices.contains(index) ? paths[index] : defaults[index].home
            let position: AccountPosition = index < 2 ? .left : .right
            return AccountConfig(id: id, home: home, position: position)
        }
        reconfigure(configs)
    }

    /// Reconfigures account homes directly from persisted path strings. This
    /// overload preserves empty slots instead of first converting them to a
    /// current-working-directory URL.
    public func reconfigure(pathStrings: [String]) {
        reconfigure(AccountConfig.accounts(for: pathStrings))
    }

    public static func split(_ states: [AccountSnapshot], side: AccountPosition) -> [AccountSnapshot] {
        let allowedIDs: Set<String> = side == .left ? ["C1", "C2"] : ["C3", "C4"]
        return states
            .filter { allowedIDs.contains($0.id) }
            .sorted { stableIndex(for: $0.id) < stableIndex(for: $1.id) }
    }

    private struct AccountFetchResult: Sendable {
        let config: AccountConfig
        let state: AccountSnapshot
        var requestID = UUID()
        /// 자동·수동 조회가 같은 요청을 공유해도 원래 작업 문맥 유지
        var operationID: UUID?
    }

    private struct FetchKey: Hashable, Sendable {
        let id: String
        let homePath: String
        let revision: Int
    }

    private final class FetchHandle: @unchecked Sendable {
        let task: Task<AccountFetchResult, Never>
        let requestID: UUID
        let accountID: String
        let waiters: SharedTaskWaiters

        /// 비동기 조회 작업과 요청 식별자 연결
        init(accountID: String, task: Task<AccountFetchResult, Never>, requestID: UUID) {
            self.accountID = accountID
            self.task = task
            self.requestID = requestID
            self.waiters = SharedTaskWaiters { task.cancel() }
        }
    }

    /// 계정별 조회 병합 및 필요 시 새로운 조회 생성
    private func fetchResult(
        config: AccountConfig,
        previous: AccountSnapshot?,
        revision: Int,
        network: Int,
        forceFresh: Bool = false
    ) async -> AccountFetchResult {
        guard acceptsNetworkRevision(network), configs.first(where: { $0.id == config.id }) == config,
              state(for: config.id)?.configurationGeneration == revision else {
            return AccountFetchResult(config: config, state: AccountSnapshot(id: config.id, status: .error))
        }
        let key = FetchKey(id: config.id, homePath: config.home.path, revision: revision)
        let handle: FetchHandle
        let waiterID = UUID()
        if !forceFresh, let existing = inFlightFetches[key], !existing.task.isCancelled, existing.waiters.tryAdd(waiterID) {
            handle = existing
        } else {
            let requestID = UUID()
            let operationID = DiagnosticLogContext.operationID ?? requestID
            let logger = DiagnosticLogContext.active
            let onLogin: @Sendable (String) async -> Void = { [weak self] email in
                guard config.provider.capabilities.usesCurrentLogin else { return }
                await self?.restoreCurrentLogin(email, config: config, requestID: requestID,
                                                revision: revision, network: network)
            }
            let load: AccountStateLoader = { [stateLoader] in try await stateLoader($0, onLogin) }
            let task = Task.detached(priority: nil) {
                let started = ProcessInfo.processInfo.systemUptime
                logger.record(.quotaRefreshStarted, operationID: operationID, accountID: config.id,
                              fields: [.requestID: .identifier(requestID.uuidString),
                                       .generation: .integer(revision), .forceFresh: .boolean(forceFresh)])
                var result = await DiagnosticLogContext.$logger.withValue(logger) {
                    await DiagnosticLogContext.$operationID.withValue(operationID) {
                        await Self.fetch(config: config, previous: previous, loader: load)
                    }
                }
                result.requestID = requestID
                result.operationID = operationID
                var fields = DiagnosticLogContext.resetFields(before: previous, after: result.state)
                fields[.requestID] = .identifier(requestID.uuidString)
                fields[.status] = .identifier(result.state.status.rawValue)
                fields[.durationMS] = DiagnosticLogContext.elapsedMS(since: started)
                logger.record(.quotaRefreshFinished, level: result.state.status == .normal ? .notice : .error,
                              operationID: operationID, accountID: config.id, fields: fields)
                return result
            }
            let created = FetchHandle(accountID: config.id, task: task, requestID: requestID)
            _ = created.waiters.tryAdd(waiterID)
            inFlightFetches[key] = created
            activeFetches[requestID] = created
            handle = created
        }

        latestRequestIDs[config.id] = handle.requestID
        let result = await withTaskCancellationHandler {
            await handle.task.value
        } onCancel: {
            handle.waiters.remove(waiterID)
        }
        handle.waiters.remove(waiterID)
        if !handle.waiters.hasWaiters {
            activeFetches[handle.requestID] = nil
            if inFlightFetches[key] === handle {
                inFlightFetches[key] = nil
            }
        }
        return result
    }

    /// 앱 종료 시 덮어쓴 이전 조회까지 취소하고 제한시간 내 자식 종료 대기
    public func shutdown(timeout: TimeInterval = 2) async {
        shuttingDown = true
        initialRestoreTask?.cancel()
        let handles = Array(activeFetches.values)
        for handle in handles { handle.task.cancel() }
        let deadline = Date().addingTimeInterval(timeout)
        while !activeFetches.isEmpty && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    nonisolated private static func fetch(
        config: AccountConfig,
        previous: AccountSnapshot?,
        loader: AccountStateLoader
    ) async -> AccountFetchResult {
        guard config.isConfigured else {
            return AccountFetchResult(
                config: config,
                state: AccountSnapshot.notConfigured(id: config.id)
            )
        }
        do {
            var state = try await loader(config)
            state.id = config.id
            state.provider = config.provider
            state.connectionID = config.connectionID
            if state.provider.capabilities.usageRestrictions, state.codexUsageAccess != nil || previous?.codexUsageAccess != nil {
                let owner = previous?.restrictionOwner ?? previous?.email
                let transient = state.email == nil && shouldPreservePreviousSnapshot(for: state.status)
                let matches = state.email != nil && state.email == owner
                    && (state.planType == nil || previous?.planType == nil || state.planType == previous?.planType)
                let inherit = (transient || matches) && state.status != .loginRequired && state.status != .codexNotFound
                state.codexUsageAccess = (state.codexUsageAccess ?? CodexUsageAccess())
                    .merging(previous: inherit ? previous?.codexUsageAccess : nil)
                if state.codexUsageAccess?.isBlocked == true {
                    state.restrictionOwner = state.email ?? (inherit ? owner : nil)
                    state.status = .error
                    state.errorMessage = state.codexUsageAccess?.message
                }
            }
            if !state.provider.capabilities.usesCurrentLogin,
               Self.shouldPreservePreviousSnapshot(for: state.status), state.codexUsageAccess?.isBlocked != true {
                state = Self.mergedNonNormalState(state, previous: previous)
            }
            return AccountFetchResult(config: config, state: state)
        } catch {
            return AccountFetchResult(
                config: config,
                state: AccountSnapshot(id: config.id, status: .error, errorMessage: String(describing: error),
                                    provider: config.provider)
            )
        }
    }

    /// Only failures with a verified identity can reuse unexpired windows.
    nonisolated static func shouldPreservePreviousSnapshot(for status: AccountStatus) -> Bool {
        switch status {
        case .timeout, .error:
            return true
        case .notConfigured, .normal, .offline, .loading, .loginRequired, .codexNotFound:
            return false
        }
    }

    /// 동일 로그인 계정의 조회 실패 시 유효 캐시 보완 및 만료 구간의 재등장 차단
    nonisolated private static func mergedNonNormalState(
        _ returned: AccountSnapshot,
        previous: AccountSnapshot?
    ) -> AccountSnapshot {
        if returned.provider.capabilities.requiresQuotaOwner {
            guard let owner = returned.quotaOwnerID, !owner.isEmpty, previous?.quotaOwnerID == owner else { return returned }
        }
        guard let previous, let email = returned.email, !email.isEmpty, previous.email == email,
              previous.provider == returned.provider,
              returned.planType == nil || returned.planType == previous.planType else { return returned }
        var state = returned
        let now = Date()
        if state.primaryUsedPercent == nil, previous.primaryResetAt.map({ $0 > now }) == true {
            state.primaryUsedPercent = previous.primaryUsedPercent
            state.primaryResetAt = previous.primaryResetAt
            state.primaryWindowMinutes = previous.primaryWindowMinutes
        }
        if state.secondaryUsedPercent == nil, previous.secondaryResetAt.map({ $0 > now }) == true {
            state.secondaryUsedPercent = previous.secondaryUsedPercent
            state.secondaryResetAt = previous.secondaryResetAt
            state.secondaryWindowMinutes = previous.secondaryWindowMinutes
        }
        if state.additionalWindows.isEmpty {
            state.additionalWindows = previous.additionalWindows.filter { $0.resetAt.map { $0 > now } == true }
        }
        if state.detailWindows.isEmpty {
            state.detailWindows = previous.detailWindows.filter { $0.resetAt.map { $0 > now } == true }
        }
        state.planType = state.planType ?? previous.planType
        state.lastUpdated = state.lastUpdated ?? previous.lastUpdated
        return state
    }

    /// 최신 상태 및 정상 스냅샷 저장 후 조기 리셋 이벤트 전달
    private func apply(_ result: AccountFetchResult) {
        guard appliedRequestIDs[result.config.id] != result.requestID else { return }
        appliedRequestIDs[result.config.id] = result.requestID
        guard let index = states.firstIndex(where: { $0.id == result.config.id }) else { return }
        var state = result.state
        // The login callback may have restored a verified snapshot after the fetch began.
        if state.provider.capabilities.usesCurrentLogin, Self.shouldPreservePreviousSnapshot(for: state.status) {
            state = Self.mergedNonNormalState(state, previous: states[index])
        }
        if state.provider.capabilities.requiresQuotaOwner {
            if state.quotaOwnerID != states[index].quotaOwnerID { observations.invalidate(state.id) }
            if let cached = preferencesStore.quotaSnapshot(for: result.config.home),
               let email = state.email, !email.isEmpty,
               cached.email != email || (state.quotaOwnerID != nil && cached.quotaOwnerID != state.quotaOwnerID) {
                preferencesStore.removeQuotaSnapshot(for: result.config.home)
            }
            if Self.shouldPreservePreviousSnapshot(for: state.status), let owner = state.quotaOwnerID,
               state.lastUpdated == nil {
                let cached = Self.initialState(for: result.config, preferencesStore: preferencesStore,
                                               network: networkState, quotaOwnerID: owner)
                state = Self.mergedNonNormalState(state, previous: cached)
            }
        }
        state.connectionID = result.config.connectionID
        state.configurationGeneration = states[index].configurationGeneration
        let observation = observations.observe(&state, previous: states[index], now: observationNow(),
                                               uptime: observationUptime(), interval: preferencesStore.refreshIntervalMinutes)
        if let stale = observation.staleBaseline {
            states[index] = stale
            refreshRecoveryStates[state.id] = nil
            logQuotaResult(.quotaResultDiscarded, result: result, reason: "stale_snapshot")
            return
        }
        let changes = observation.changes
        if state.status == .loginRequired, let home = result.config.configuredHome {
            preferencesStore.removeQuotaSnapshot(for: home)
        }
        states[index] = state
        refreshRecoveryStates[state.id] = nil
        if state.status == .normal, state.planTier.rank == .unknown, !state.planTier.rawCode.isEmpty {
            DiagnosticLogContext.record(.unknownPlan, accountID: state.id,
                                        fields: [.provider: .identifier(state.provider.rawValue)])
        }
        logQuotaResult(.quotaResultApplied, result: result)
        guard result.config.isConfigured, result.state.status == .normal else { return }
        let resetNotification = EarlyQuotaReset.notification(accountID: state.id, changes: changes, now: observationNow())
        saveVerifiedSnapshot(state)
        if let resetNotification { onEarlyQuotaReset?(resetNotification) }
    }

    /// 조회 식별자와 세대로 화면 반영·무시 결과의 연결 기록
    private func logQuotaResult(_ event: DiagnosticEvent, result: AccountFetchResult, reason: String? = nil) {
        var fields: [DiagnosticField: DiagnosticValue] = [
            .requestID: .identifier(result.requestID.uuidString),
            .status: .identifier(result.state.status.rawValue),
            .generation: .integer(state(for: result.config.id)?.configurationGeneration ?? 0),
        ]
        if let reason { fields[.reason] = .identifier(reason) }
        (DiagnosticLogContext.active).record(
            event, operationID: result.operationID ?? DiagnosticLogContext.operationID ?? result.requestID,
            accountID: result.config.id, fields: fields
        )
    }

    /// Never expose the shared CLI folder's cache until this request has identified its owner.
    private func restoreCurrentLogin(_ email: String, config: AccountConfig, requestID: UUID,
                                     revision: Int, network: Int) {
        guard !email.isEmpty, acceptsNetworkRevision(network), latestRequestIDs[config.id] == requestID,
              configs.contains(config), let index = states.firstIndex(where: { $0.id == config.id }),
              states[index].configurationGeneration == revision, states[index].isRefreshing else { return }
        let cached = preferencesStore.quotaSnapshot(for: config.home)
        if cached == nil, states[index].email == nil { return }
        if let cached, cached.provider != config.provider || cached.email != email {
            preferencesStore.removeQuotaSnapshot(for: config.home)
        }
        if states[index].email == email, states[index].lastUpdated != nil { return }
        var restored = Self.initialState(for: config, preferencesStore: preferencesStore, network: networkState,
                                         currentLogin: email)
        restored.configurationGeneration = revision
        refreshRecoveryStates[config.id] = restored
        restored.isWaitingForRefresh = false
        states[index] = restored
    }

    private static func offlineReading(for config: AccountConfig, preferencesStore: PreferencesStore) -> AccountSnapshot.OfflineReading? {
        guard config.provider.capabilities.requiresQuotaOwner || config.provider.capabilities.usesCurrentLogin,
              let id = config.connectionID, preferencesStore.connectionIDs[config.id] == id.uuidString,
              preferencesStore.accountConfigs.contains(config),
              let snapshot = preferencesStore.quotaSnapshot(for: config.home),
              snapshot.provider == config.provider else { return nil }
        return .init(snapshot)
    }

    private static func initialState(
        for config: AccountConfig,
        preferencesStore: PreferencesStore,
        network: NetworkState,
        currentLogin: String? = nil, quotaOwnerID: String? = nil
    ) -> AccountSnapshot {
        guard config.isConfigured else {
            return AccountSnapshot.notConfigured(id: config.id)
        }
        guard let snapshot = preferencesStore.quotaSnapshot(for: config.home),
              (snapshot.provider ?? .codex) == config.provider,
              !config.provider.capabilities.requiresQuotaOwner ||
                (quotaOwnerID?.isEmpty == false && quotaOwnerID == snapshot.quotaOwnerID),
              !config.provider.capabilities.usesCurrentLogin ||
                (currentLogin != nil && snapshot.email == currentLogin && snapshot.lastUpdated != nil) else {
            var state = AccountSnapshot.loading(id: config.id)
            if network == .offline {
                state.status = .offline
                state.offlineReading = offlineReading(for: config, preferencesStore: preferencesStore)
            }
            state.provider = config.provider
            state.connectionID = config.connectionID
            state.isWaitingForRefresh = true
            return state
        }
        var state = AccountSnapshot(
            id: config.id,
            email: snapshot.email,
            planType: snapshot.planType,
            primaryUsedPercent: snapshot.primaryUsedPercent,
            secondaryUsedPercent: snapshot.secondaryUsedPercent,
            primaryRemainingPercent: snapshot.primaryRemainingPercent,
            secondaryRemainingPercent: snapshot.secondaryRemainingPercent,
            primaryResetAt: snapshot.primaryResetAt,
            secondaryResetAt: snapshot.secondaryResetAt,
            primaryWindowMinutes: snapshot.primaryWindowMinutes, secondaryWindowMinutes: snapshot.secondaryWindowMinutes,
            resetCredits: snapshot.resetCredits,
            lastUpdated: snapshot.lastUpdated,
            status: network == .offline ? .offline : .loading,
            provider: config.provider
        )
        state.connectionID = config.connectionID
        state.quotaOwnerID = snapshot.quotaOwnerID
        // Observed clocks keep the previous reading during startup verification. The loading
        // state is never a live quota. Fixed clocks can discard expired values immediately.
        let now = Date()
        let hideExpired = network == .online && config.provider.capabilities.resetClock == .fixed
        state.additionalWindows = (snapshot.additionalWindows ?? []).filter { window in
            !hideExpired || window.resetAt.map { $0 > now } != false
        }
        for model in state.additionalWindows {
            if let evidence = snapshot.modelResetEvidence?[model.id], evidence.matches(model.resetAt) {
                state.observations[model.id]?.resetEvidence = evidence
                state.observations[model.id]?.resetObservation = .stableObserved
            }
        }
        state.hasNoFixedLimit = snapshot.hasNoFixedLimit == true
        state.detailWindows = snapshot.detailWindows ?? []
        if hideExpired {
            if let reset = state.primaryResetAt, reset <= now {
                state.primaryUsedPercent = nil
                state.primaryResetAt = nil
                state.primaryWindowMinutes = nil
            }
            if let reset = state.secondaryResetAt, reset <= now {
                state.secondaryUsedPercent = nil
                state.secondaryResetAt = nil
                state.secondaryWindowMinutes = nil
            }
            state.detailWindows.removeAll { $0.resetAt.map { $0 <= now } == true }
        }
        state.isWaitingForRefresh = true
        if let evidence = snapshot.primaryResetEvidence, evidence.matches(state.primaryResetAt) {
            state.primaryResetEvidence = evidence
            state.primaryResetObservation = .stableObserved
        }
        if let evidence = snapshot.secondaryResetEvidence, evidence.matches(state.secondaryResetAt) {
            state.secondaryResetEvidence = evidence
            state.secondaryResetObservation = .stableObserved
        }
        return state
    }

    /// 직전 경로 세대를 유지한 로딩 상태 구성 및 이전 오류 해제
    private static func loadingState(for config: AccountConfig, previous: AccountSnapshot?) -> AccountSnapshot {
        guard config.isConfigured else {
            var state = AccountSnapshot.notConfigured(id: config.id)
            state.configurationGeneration = previous?.configurationGeneration ?? 0
            return state
        }
        guard let previous else { return AccountSnapshot.loading(id: config.id) }
        var state = previous
        state.status = .loading
        state.isWaitingForRefresh = false
        state.errorMessage = nil
        return state
    }

    private static func normalizeConfigs(_ input: [AccountConfig]) -> [AccountConfig] {
        let defaults = AccountConfig.defaultAccounts()
        let byID = Dictionary(input.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return stableAccountIDs.enumerated().map { index, id in
            byID[id] ?? defaults[index]
        }
    }

    private static func stableIndex(for id: String) -> Int {
        stableAccountIDs.firstIndex(of: id) ?? stableAccountIDs.count
    }
}
