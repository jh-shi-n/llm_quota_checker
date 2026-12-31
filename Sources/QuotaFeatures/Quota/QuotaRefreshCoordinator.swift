import QuotaCore
// 목적: 캐시 유효성에 따른 시작 조회 횟수와 큰 일정 변경의 재확인
// 이용처: 앱 시작·주기 조회·수동 새로고침의 공통 할당량 조회
// 사용방법: refreshAll(startup:) 또는 refresh(accountID:startup:) 호출
import Foundation

/// 토큰 생성 없이 할당량 조회만 사용하는 캐시 비교·3초 간격 확인
@MainActor
public final class QuotaRefreshCoordinator {
    private let store: AccountSnapshotStore
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void
    private struct Request: Hashable {
        let id: String
        let generation: Int
        let network: Int
    }
    private var running: [Request: [AsyncStream<AccountSnapshot>.Continuation]] = [:]
    private var wakeChecks = Set<Request>()

    /// 실제 저장소와 테스트 가능한 시계·대기 연결
    public init(store: AccountSnapshotStore, now: @escaping () -> Date = { Date() },
                sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.store = store
        self.now = now
        self.sleep = sleep
    }

    /// One fresh observation for an action that owns its own confirmation or retry loop.
    public func observe(accountID: String) async -> AccountSnapshotStore.RefreshOutcome {
        let network = store.networkRevision
        guard store.acceptsNetworkRevision(network), let original = store.state(for: accountID) else { return .superseded }
        await store.waitForInitialCache()
        guard store.acceptsNetworkRevision(network), let current = store.state(for: accountID),
              current.connectionID == original.connectionID,
              current.configurationGeneration == original.configurationGeneration else { return .superseded }
        return await store.refreshOutcome(accountID: accountID, forceFresh: true)
    }

    public func current(_ id: String) -> AccountSnapshot? { store.state(for: id) }

    /// 등록 계정별 확인을 병행하되 동일 계정의 중복 확인 차단
    public func refreshAll(startup: Bool = false, afterWake: Bool = false) async {
        let network = store.networkRevision
        guard store.acceptsNetworkRevision(network) else { return }
        let wake = afterWake ? now() : nil
        await withTaskGroup(of: Void.self) { group in
            for config in store.configs where config.isConfigured {
                let id = config.id
                group.addTask {
                    if let wake {
                        await self.refreshAfterWake(id, network: network, wake: wake)
                    } else {
                        await self.refresh(accountID: id, startup: startup, network: network)
                    }
                }
            }
        }
    }

    /// Join a pre-sleep request. If it timed out or still describes the old window,
    /// take one fresh sample without waiting for the next polling interval.
    private func refreshAfterWake(_ id: String, network: Int, wake: Date) async {
        guard store.acceptsNetworkRevision(network), let initial = current(id) else { return }
        let request = Request(id: id, generation: initial.configurationGeneration, network: network)
        guard wakeChecks.insert(request).inserted else { return }
        defer { wakeChecks.remove(request) }
        if running[request] != nil {
            guard let result = await refreshForBoundary(accountID: id),
                  store.acceptsNetworkRevision(network), let active = current(id),
                  active.configurationGeneration == request.generation,
                  active.connectionID == initial.connectionID else { return }
            switch result.status {
            case .normal:
                if let updated = result.lastUpdated, updated >= wake, abs(updated.timeIntervalSince(now())) <= 30 { return }
            case .error, .timeout, .loading: break
            case .offline, .loginRequired, .notConfigured, .codexNotFound: return
            }
        }
        await refresh(accountID: id, startup: false, network: network)
    }

    /// 도달 시점에 정기·수동 조회가 이미 시작된 경우 같은 세대의 최종 결과를 기다린다.
    /// 대기 중인 알림의 취소는 기존 조회에 전파하지 않는다.
    func refreshForBoundary(accountID: String) async -> AccountSnapshot? {
        let network = store.networkRevision
        guard store.acceptsNetworkRevision(network), let state = current(accountID) else { return nil }
        let request = Request(id: accountID, generation: state.configurationGeneration, network: network)
        if running[request] != nil {
            let (results, listener) = AsyncStream.makeStream(of: AccountSnapshot.self)
            running[request]?.append(listener)
            for await result in results { return store.acceptsNetworkRevision(network) ? result : nil }
            return nil
        }
        await refresh(accountID: accountID)
        guard store.acceptsNetworkRevision(network), let result = current(accountID),
              result.configurationGeneration == request.generation else { return nil }
        return result
    }

    /// 캐시 없음·만료는 두 번, 유효 캐시는 한 번 비교, 큰 변경은 추가 확인
    public func refresh(accountID: String, startup: Bool = false) async {
        await refresh(accountID: accountID, startup: startup, network: store.networkRevision)
    }

    private func refresh(accountID: String, startup: Bool, network: Int) async {
        guard store.acceptsNetworkRevision(network),
              let generation = store.state(for: accountID)?.configurationGeneration else { return }
        let request = Request(id: accountID, generation: generation, network: network)
        guard running[request] == nil else { return }
        running[request] = []
        defer {
            let listeners = running.removeValue(forKey: request) ?? []
            for listener in listeners {
                if store.acceptsNetworkRevision(network), let result = current(accountID), result.configurationGeneration == generation {
                    listener.yield(result)
                }
                listener.finish()
            }
        }
        await store.waitForInitialCache()
        guard store.acceptsNetworkRevision(network), store.state(for: accountID)?.configurationGeneration == generation else { return }
        var previous = store.state(for: accountID)
        let pending = store.pendingQuotaBaseline(for: accountID)
        _ = await observe(accountID: accountID)
        guard store.acceptsNetworkRevision(network), var first = store.state(for: accountID), first.configurationGeneration == generation else { return }
        if let pending, first.status == .normal, pending.acceptsIdentity(of: first) { previous = pending }
        // The current-login CLI supplies absolute deadlines in its verified usage response.
        if first.provider.capabilities.usesCurrentLogin, first.provider.capabilities.resetClock == .fixed { return }
        if first.provider.capabilities.resetClock == .fixed, let previous, previous.acceptsIdentity(of: first),
           [.normal, .error, .timeout].contains(first.status),
           Self.hasMissingExpiredWindow(previous: previous, current: first, now: now()) {
            do { try await sleep(3) } catch { return }
            guard store.acceptsNetworkRevision(network), let active = store.state(for: accountID), active.acceptsIdentity(of: first) else { return }
            _ = await observe(accountID: accountID)
            guard store.acceptsNetworkRevision(network), let retried = store.state(for: accountID), retried.acceptsIdentity(of: first) else { return }
            first = retried
        }
        guard first.status == .normal,
              let firstUpdated = first.lastUpdated, abs(firstUpdated.timeIntervalSince(now())) <= 30 else { return }
        let scheduleWindows = Self.scheduleRecheckWindows(previous: previous, current: first, now: now())
        let changedWindows = Self.largeChangeWindows(previous: previous, current: first)
        if !changedWindows.isEmpty, var baseline = previous {
            baseline.status = .normal
            for change in QuotaResetChange.detect(previous: baseline, current: first, now: now()) {
                DiagnosticLogContext.record(.quotaResetDetected, accountID: accountID, fields: [
                    .reason: .identifier("cached_schedule_changed"), .window: .identifier(change.window.rawValue),
                    .cause: .identifier(change.cause.rawValue)
                ])
            }
        }
        var verificationWindows = scheduleWindows
        for window in changedWindows where !verificationWindows.contains(window) { verificationWindows.append(window) }
        if startup && previous?.acceptsIdentity(of: first) == false {
            if first.primaryResetAt.map({ $0.timeIntervalSince1970.isFinite }) == true,
               !verificationWindows.contains(.primary) { verificationWindows.append(.primary) }
            if first.secondaryResetAt.map({ $0.timeIntervalSince1970.isFinite }) == true,
               !verificationWindows.contains(.secondary) { verificationWindows.append(.secondary) }
        }
        let modelIDs = Self.modelRechecks(previous: previous, current: first, now: now())
        if !verificationWindows.isEmpty || !modelIDs.isEmpty {
            store.beginResetVerification(expected: first, windows: verificationWindows, modelIDs: modelIDs)
            do { try await sleep(3) } catch {
                if network == store.networkRevision {
                    store.endResetVerification(expected: first, windows: verificationWindows, modelIDs: modelIDs)
                }
                return
            }
            guard store.acceptsNetworkRevision(network), let active = store.state(for: accountID),
                  active.lastUpdated == first.lastUpdated, active.acceptsIdentity(of: first),
                  await observe(accountID: accountID).isSuccess,
                  store.acceptsNetworkRevision(network),
                  let second = store.state(for: accountID),
                  second.lastUpdated.map({ $0 > firstUpdated }) == true else {
                guard network == store.networkRevision else { return }
                store.endResetVerification(expected: first, windows: verificationWindows, modelIDs: modelIDs)
                return
            }
            store.finishResetVerification(expected: second, comparedTo: first, windows: verificationWindows, modelIDs: modelIDs)
        } else if startup, let previous {
            store.finishResetVerification(expected: first, comparedTo: previous, modelIDs: first.additionalWindows.map(\.id))
        }
    }

    /// Claude 초기화 경계의 만료·누락 구간에 한정한 추가 조회 판별
    private static func hasMissingExpiredWindow(previous: AccountSnapshot, current: AccountSnapshot, now: Date) -> Bool {
        for (oldReset, newReset, used) in [
            (previous.primaryResetAt, current.primaryResetAt, current.primaryUsedPercent),
            (previous.secondaryResetAt, current.secondaryResetAt, current.secondaryUsedPercent)
        ] {
            if let oldReset, oldReset <= now,
               current.status != .normal || used == nil || newReset.map({ $0 <= now }) != false { return true }
        }
        return previous.additionalWindows.contains { model in
            guard let reset = model.resetAt, reset <= now else { return false }
            return current.status != .normal || current.observations[model.id]?.resetAt.map { $0 <= now } != false
        }
    }

    /// 현재 응답에 제공된 한도만 대상으로 신규·만료 일정을 재확인
    public static func needsScheduleRecheck(previous: AccountSnapshot?, current: AccountSnapshot, now: Date) -> Bool {
        !scheduleRecheckWindows(previous: previous, current: current, now: now).isEmpty
            || !modelRechecks(previous: previous, current: current, now: now).isEmpty
    }

    private static func modelRechecks(previous: AccountSnapshot?, current: AccountSnapshot, now: Date) -> [String] {
        guard current.provider.capabilities.resetClock == .observed else { return [] }
        return current.additionalWindows.filter { model in
            guard let reset = model.resetAt, reset > now, reset.timeIntervalSince1970.isFinite else { return false }
            guard let previous, previous.acceptsIdentity(of: current),
                  let old = previous.observations[model.id]?.resetAt, old > now else { return true }
            return needsChangeVerification(old: old, new: reset, previous: previous, current: current)
        }.map(\.id)
    }

    private static func needsChangeVerification(old: Date, new: Date, previous: AccountSnapshot, current: AccountSnapshot) -> Bool {
        let delta = new.timeIntervalSince(old)
        guard abs(delta) >= 60 else { return false }
        guard let updated = current.lastUpdated, let baseline = previous.lastUpdated else { return true }
        return abs(delta - updated.timeIntervalSince(baseline)) > 60
    }

    /// 신규·만료 조건에 해당하는 재확인 한도만 반환
    public static func scheduleRecheckWindows(
        previous: AccountSnapshot?, current: AccountSnapshot, now: Date
    ) -> [EarlyQuotaReset.Window] {
        let providedSchedules = [current.primaryResetAt, current.secondaryResetAt]
            .contains { $0.map { $0.timeIntervalSince1970.isFinite } == true }
        if providedSchedules, previous?.lastUpdated == nil {
            var windows: [EarlyQuotaReset.Window] = []
            if current.primaryResetAt.map({ $0.timeIntervalSince1970.isFinite }) == true { windows.append(.primary) }
            if current.secondaryResetAt.map({ $0.timeIntervalSince1970.isFinite }) == true { windows.append(.secondary) }
            return windows
        }
        var windows: [EarlyQuotaReset.Window] = []
        for (window, old, fresh) in [
            (EarlyQuotaReset.Window.primary, previous?.primaryResetAt, current.primaryResetAt),
            (EarlyQuotaReset.Window.secondary, previous?.secondaryResetAt, current.secondaryResetAt)
        ] {
            guard let fresh, fresh.timeIntervalSince1970.isFinite else { continue }
            guard let old, old.timeIntervalSince1970.isFinite, old > now else {
                windows.append(window)
                continue
            }
        }
        return windows
    }

    /// 조회 경과에 비례한 이동을 제외한 1분 이상의 갑작스러운 일정 변경 판별
    public static func hasLargeChange(previous: AccountSnapshot?, current: AccountSnapshot) -> Bool {
        !largeChangeWindows(previous: previous, current: current).isEmpty
    }

    /// 1분 이상의 갑작스러운 변경에 해당하는 한도 반환
    public static func largeChangeWindows(previous: AccountSnapshot?, current: AccountSnapshot) -> [EarlyQuotaReset.Window] {
        guard let previous, previous.acceptsIdentity(of: current) else { return [] }
        var windows: [EarlyQuotaReset.Window] = []
        for (window, old, new) in [
            (EarlyQuotaReset.Window.primary, previous.primaryResetAt, current.primaryResetAt),
            (EarlyQuotaReset.Window.secondary, previous.secondaryResetAt, current.secondaryResetAt)
        ] {
            guard let old, let new else { continue }
            if needsChangeVerification(old: old, new: new, previous: previous, current: current) { windows.append(window) }
        }
        return windows
    }
}

/// 시작 검증과 저장된 주기 조회 선택에 따른 타이머 수명 관리
@MainActor
public final class QuotaMonitoringController {
    public let checks: QuotaRefreshCoordinator
    public let refreshService: RefreshService
    public private(set) var isStarting = false
    public var onStartupFinished: (() -> Void)?
    /// Deliver each effective path transition once, before starting any verification.
    public var onPathChange: ((AccountSnapshotStore.NetworkState) -> Void)?
    /// Offline is immediate. Online is reported after the new path has been checked.
    public var onNetworkChange: ((Bool) -> Void)?
    private let store: AccountSnapshotStore
    private let preferences: PreferencesStore
    private var startupTask: Task<Void, Never>?
    private var startupFinished = false

    /// 시작 확인과 일반 주기 조회를 같은 계정별 확인기로 연결
    public init(store: AccountSnapshotStore, preferences: PreferencesStore) {
        let checks = QuotaRefreshCoordinator(store: store)
        self.store = store
        self.checks = checks
        self.preferences = preferences
        refreshService = RefreshService(intervalMinutes: preferences.refreshIntervalMinutes,
            refresh: { await checks.refreshAll() })
    }

    /// The first path starts monitoring. Later recoveries revalidate even when polling is disabled.
    public func networkChanged(available: Bool) {
        let connected = available && store.pathIsSatisfied()
        guard store.networkState != (connected ? .online : .offline) else { return }
        stop()
        store.setNetworkAvailable(connected)
        onPathChange?(store.networkState)
        if connected {
            launch()
        } else {
            onNetworkChange?(false)
            finishStartupIfNeeded()
        }
    }

    private func finishStartupIfNeeded() {
        guard !startupFinished else { return }
        startupFinished = true
        onStartupFinished?()
    }

    /// 주기 조회 선택과 무관한 시작 검증 후 첫 주기까지 대기
    public func launch() {
        guard startupTask == nil, store.networkState == .online else { return }
        isStarting = true
        startupTask = Task {
            await checks.refreshAll(startup: true)
            guard !Task.isCancelled else { return }
            guard store.canRefresh else {
                networkChanged(available: false)
                return
            }
            isStarting = false
            startupTask = nil
            finishStartupIfNeeded()
            onNetworkChange?(true)
            if store.canRefresh && preferences.automaticRefreshEnabled { refreshService.start(skipImmediate: true) }
        }
    }

    /// 설정 ON의 즉시 조회·주기 시작 또는 OFF의 타이머 종료
    public func setEnabled(_ enabled: Bool) {
        if enabled && store.canRefresh && !isStarting { refreshService.start() }
        else { refreshService.stop() }
    }

    /// OFF 상태를 유지하며 설정 간격 변경 반영
    public func restart(minutes: Int) {
        refreshService.updateInterval(minutes: minutes)
        if preferences.automaticRefreshEnabled && store.canRefresh && !isStarting { refreshService.restart(intervalMinutes: minutes) }
    }

    /// 시작 대기·실행 중 조회·주기 타이머 종료
    public func stop() {
        startupTask?.cancel()
        startupTask = nil
        isStarting = false
        refreshService.stop()
    }
}
