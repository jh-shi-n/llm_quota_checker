import QuotaCore
// 목적: 화면 수명과 독립적인 서버 사용량 조회·마지막 정상값 보존
// 이용처: 계정 상세의 서버 집계와 조회 상태
// 사용방법: 앱에서 loader 연결 후 계정 세대별 refresh 호출
import Combine
import Foundation

/// 슬롯·설정 세대·로그인 표시 계정별 단일 요청과 마지막 정상값 영속 캐시
@MainActor
public final class AccountTokenUsageStore: ObservableObject {
    public typealias Loader = @MainActor (AccountSnapshot) async -> Result<AccountTokenUsage, CodexQuotaServiceError>
    public var loader: Loader = { _ in .failure(.notConfigured) }
    public var canRefresh: @MainActor () -> Bool = { true }
    public typealias LocalTodayLoader = @MainActor (AccountSnapshot) async -> TokenUsageSnapshot?
    public var localTodayLoader: LocalTodayLoader = { _ in nil }
    /// 로그인·추가 소스 변경 시 이전 로컬 보완값 표시 차단
    public var localTodayIdentity: @MainActor (AccountSnapshot) -> String? = { _ in nil }
    private var localIdentities: [Key: String] = [:]

    private struct Key: Hashable {
        let id: String
        let provider: ProviderID
        let connectionID: UUID?
        let generation: Int
        let email: String?
        let localOwner: String?
        /// 계정 전환 전후 결과의 표시 범위 분리
        init(_ account: AccountSnapshot) {
            provider = account.provider
            localOwner = account.provider.capabilities.tokenSource == .claudeLocal ? account.verifiedLoginID : nil
            connectionID = account.connectionID
            id = account.id; generation = account.configurationGeneration; email = account.email
        }
    }
    private struct Operation {
        let id: UUID
        let task: Task<Void, Never>
    }
    @Published private var snapshots: [Key: AccountTokenUsage] = [:]
    @Published private var localSnapshots: [Key: TokenUsageSnapshot] = [:]
    @Published private var failures: Set<Key> = []
    @Published private var operations: [Key: Operation] = [:]
    private var attemptedAt: [Key: Date] = [:]
    private var pendingRefresh = Set<Key>()
    private var awaitingQuota = Set<Key>()
    private var offlineSince: Date?
    private var persistenceTask: Task<Void, Never>?
    private var persistenceGeneration = 0
    private let persistence: (any TokenUsageRepository)?
    private var homes: [String: String] = [:]
    private var currentAccounts: [AccountSnapshot] = []
    private var loadedHomes: Set<String> = []
    private var loadingHomes: [String: UUID] = [:]
    private var persistedSnapshots: [String: AccountTokenUsage] = [:]
    private let now: @Sendable () -> Date
    @Published public private(set) var persistenceError: String?

    /// 운영용 SQLite 또는 영속 저장 없는 테스트용 저장소 초기화
    public init(repository: (any TokenUsageRepository)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        persistence = repository
        self.now = now
    }

    /// Retain only display data. An interrupted read must not evict a previous global-login result.
    public func suspendForNetworkLoss() {
        offlineSince = now()
        pendingRefresh.formUnion(attemptedAt.keys)
        for operation in operations.values { operation.task.cancel() }
        operations.removeAll()
    }

    private static func matches(_ snapshot: AccountTokenUsage, account: AccountSnapshot) -> Bool {
        guard snapshot.source == account.provider.capabilities.tokenSource,
              snapshot.accountEmail == account.email else { return false }
        guard snapshot.source == .claudeLocal else { return true }
        if account.email == nil { return snapshot.localOwner == nil }
        return snapshot.localOwner != nil && snapshot.localOwner == account.verifiedLoginID
    }

    /// 등록 경로의 마지막 정상값 복원; 서버 조회 없이 현재 계정 세대에 연결
    public func restore(accounts: [AccountSnapshot], homes configuredHomes: [String: URL], connectionIDs: [String: String]? = nil, now: Date = Date()) {
        currentAccounts = accounts
        // A global CLI login can change without a new connection. Never persist its identity or counters.
        let transient = Set(accounts.filter { $0.provider.capabilities.usesCurrentLogin }.map(\.id))
        let nextHomes = (connectionIDs ?? configuredHomes.mapValues { $0.resolvingSymlinksInPath().standardizedFileURL.path })
            .filter { !transient.contains($0.key) }
        let active = Set(accounts.filter { $0.status != .notConfigured }.map(Key.init))
        // A cold offline dashboard can queue a read before the CLI identifies the owner.
        // Carry the request across verification, never the stored counters.
        for key in active where key.provider.capabilities.tokenUsage == .localFolder && key.email != nil {
            if pendingRefresh.contains(where: {
                $0.id == key.id && $0.connectionID == key.connectionID && $0.generation == key.generation
                    && $0.provider == key.provider && $0.localOwner == nil && ($0.email == nil || $0.email == key.email)
            }) {
                pendingRefresh.insert(key)
            }
        }
        awaitingQuota.formUnion(accounts.filter { $0.status == .offline }.map(Key.init))
        awaitingQuota.formIntersection(active)
        pendingRefresh.formIntersection(active)
        for key in Set(attemptedAt.keys).union(snapshots.keys).union(operations.keys)
            where key.provider.capabilities.tokenUsage == .localFolder && !active.contains(key) {
            operations.removeValue(forKey: key)?.task.cancel()
            snapshots[key] = nil
            failures.remove(key)
            attemptedAt[key] = nil
        }
        for (id, old) in homes where old != nextHomes[id] {
            invalidate(accountID: id, removeCache: !nextHomes.values.contains(old))
        }
        let changed = homes != nextHomes
        homes = nextHomes
        if changed { persistenceGeneration += 1; loadingHomes.removeAll() }
        let generation = persistenceGeneration
        let missing = Set(accounts.filter { $0.status != .notConfigured }.compactMap { homes[$0.id] }).subtracting(loadedHomes).subtracting(loadingHomes.keys)
        for account in accounts {
            let key = Key(account)
            // A folder-only connection has no successful account lookup to wait for.
            let folderOnly = account.provider.capabilities.tokenUsage == .localFolder
                && !account.provider.capabilities.usesCurrentLogin && account.email == nil
                && [.loginRequired, .codexNotFound, .error, .timeout].contains(account.status)
            if (account.status == .normal || folderOnly) && canRefresh() {
                awaitingQuota.remove(key)
                if pendingRefresh.remove(key) != nil { refresh(for: account, force: true) }
            }
            guard let home = homes[account.id], snapshots[Key(account)] == nil,
                  let snapshot = persistedSnapshots[home],
                  snapshot.fetchedAt.addingTimeInterval(CachePolicy.lifetime) > now,
                  Self.matches(snapshot, account: account) else { continue }
            snapshots[Key(account)] = snapshot
        }
        if awaitingQuota.isEmpty && canRefresh() { offlineSince = nil }
        guard let persistence, changed || !missing.isEmpty else { return }
        let reservationID = UUID()
        for home in missing { loadingHomes[home] = reservationID }
        let allHomes = Set(homes.values)
        let previous = persistenceTask
        persistenceTask = Task { [weak self] in
            await previous?.value
            do {
                let restored = try await DatabaseWorkQueue.perform {
                    if changed { try persistence.cleanup(homes: allHomes, now: now) }
                    var restored: [String: AccountTokenUsage] = [:]
                    var failed = Set<String>()
                    for home in missing {
                        do { restored[home] = try persistence.load(home: home, now: now) }
                        catch { failed.insert(home) }
                    }
                    return (restored, failed)
                }
                guard let self, self.persistenceGeneration == generation else { return }
                let completed = Set(missing.filter { self.loadingHomes[$0] == reservationID })
                for (home, value) in restored.0 where completed.contains(home) && self.persistedSnapshots[home] == nil { self.persistedSnapshots[home] = value }
                for account in self.currentAccounts {
                    guard let home = self.homes[account.id], self.snapshots[Key(account)] == nil,
                          let snapshot = self.persistedSnapshots[home],
                          Self.matches(snapshot, account: account) else { continue }
                    self.snapshots[Key(account)] = snapshot
                }
                for home in completed { self.loadingHomes[home] = nil }
                self.loadedHomes.formUnion(completed.subtracting(restored.1))
                self.persistenceError = restored.1.isEmpty ? nil : AppErrorCode.tokenCacheRead.message("마지막 토큰 사용량을 복원하지 못했습니다.")
            } catch {
                guard let self, self.persistenceGeneration == generation else { return }
                for home in missing where self.loadingHomes[home] == reservationID { self.loadingHomes[home] = nil }
                self.persistenceError = AppErrorCode.tokenCacheRead.message("마지막 토큰 사용량을 복원하지 못했습니다.")
            }
        }
    }

    /// 진행 중 영속 캐시 작업 완료 대기
    public func waitForPersistence() async { await persistenceTask?.value }

    /// 순서가 필요한 쓰기·삭제를 UI 밖에서 실행
    private func enqueuePersistence(_ operation: @escaping @Sendable () throws -> Void) {
        let previous = persistenceTask
        persistenceTask = Task { [weak self] in
            await previous?.value
            do { try await DatabaseWorkQueue.perform(operation); self?.persistenceError = nil }
            catch { self?.persistenceError = AppErrorCode.tokenCacheWrite.message("토큰 사용량 캐시를 저장·정리하지 못했습니다.") }
        }
    }

    /// 현재 제공자 출처와 일치하는 마지막 정상 집계 조회
    public func snapshot(for account: AccountSnapshot) -> AccountTokenUsage? {
        guard let value = snapshots[Key(account)], value.source == account.provider.capabilities.tokenSource else { return nil }
        return value
    }
    /// Hold the chart's calendar at disconnect so a local reading never moves to another UTC day.
    package func displayDate(for account: AccountSnapshot) -> Date {
        if account.status == .offline, let offlineSince { return offlineSince }
        return now()
    }
    /// 폴더 합계는 계정 사용량과 분리한다. 같은 홈에 여러 로그인 기록이 남을 수 있다.
    public func folderTodaySnapshot(for account: AccountSnapshot) -> TokenUsageSnapshot? {
        guard localIdentities[Key(account)] == (localTodayIdentity(account) ?? ""),
              let snapshot = localSnapshots[Key(account)],
              AccountTokenUsage.reportingCalendar.isDate(snapshot.generatedAt, inSameDayAs: displayDate(for: account)) else { return nil }
        return snapshot
    }
    /// 현재 계정의 조회 진행 여부
    public func isLoading(for account: AccountSnapshot) -> Bool { operations[Key(account)] != nil }
    /// 정상 캐시와 별도로 유지되는 마지막 조회 실패 여부
    public func hasFailed(for account: AccountSnapshot) -> Bool { failures.contains(Key(account)) }

    /// 자동 재진입은 5분 간격, 명시적 갱신은 즉시 실행
    @discardableResult
    public func refresh(for account: AccountSnapshot, force: Bool = false) -> Task<Void, Never>? {
        let key = Key(account)
        guard account.provider.capabilities.tokenUsage != nil, account.status != .notConfigured, operations[key] == nil else { return nil }
        guard canRefresh(), account.status != .offline, !awaitingQuota.contains(key) else {
            pendingRefresh.insert(key)
            return nil
        }
        if account.provider.capabilities.usesCurrentLogin && account.email == nil { return nil }
        let reference = now()
        if !force, let attempted = attemptedAt[key], reference.timeIntervalSince(attempted) < 300,
           AccountTokenUsage.reportingCalendar.isDate(attempted, inSameDayAs: reference) { return nil }
        attemptedAt[key] = reference
        let id = UUID()
        let task = Task { @MainActor in
            defer { if operations[key]?.id == id { operations[key] = nil } }
            guard !Task.isCancelled, canRefresh(), operations[key]?.id == id else { return }
            let result = await loader(account)
            guard !Task.isCancelled, canRefresh(), operations[key]?.id == id else { return }
            var allowFolderSummary = false
            switch result {
            case let .success(snapshot) where snapshot.source == account.provider.capabilities.tokenSource
                && (snapshot.source != .claudeLocal || Self.matches(snapshot, account: account))
                && (!account.provider.capabilities.usesCurrentLogin || snapshot.accountEmail == account.email):
                allowFolderSummary = true
                snapshots[key] = snapshot
                failures.remove(key)
                if !account.provider.capabilities.usesCurrentLogin, let home = homes[account.id] {
                    persistedSnapshots[home] = snapshot
                    if let persistence {
                        enqueuePersistence { try persistence.save(snapshot, home: home) }
                    }
                }
            case .success, .failure(.cancelled), .failure(.notConfigured):
                if account.provider.capabilities.tokenUsage == .localFolder { snapshots[key] = nil }
                failures.insert(key)
            case .failure(.timeout), .failure(.transport), .failure(.processCrashed):
                allowFolderSummary = true
                failures.insert(key)
            case .failure: failures.insert(key)
            }
            let today = AccountUsageCalendar.label(now())
            if !allowFolderSummary || account.provider.capabilities.tokenUsage != .serverAccount
                || snapshots[key]?.days?.contains(where: { $0.date == today }) == true {
                localSnapshots[key] = nil
                localIdentities[key] = nil
            } else {
                let identity = localTodayIdentity(account) ?? ""
                let local = await localTodayLoader(account)
                guard !Task.isCancelled, canRefresh(), operations[key]?.id == id else { return }
                localSnapshots[key] = nil
                localIdentities[key] = nil
                if let local, identity == (localTodayIdentity(account) ?? ""), local.availability == .available,
                   AccountTokenUsage.reportingCalendar.isDate(local.generatedAt, inSameDayAs: now()) {
                    localIdentities[key] = identity
                    localSnapshots[key] = local
                }
            }
            await persistenceTask?.value
        }
        operations[key] = Operation(id: id, task: task)
        return task
    }

    /// 변경된 슬롯의 요청·캐시만 제거하여 다른 계정의 정상 결과 유지
    public func invalidate(accountID: String, removeCache: Bool = true) {
        for (key, operation) in operations where key.id == accountID {
            operation.task.cancel()
            operations[key] = nil
        }
        snapshots = snapshots.filter { $0.key.id != accountID }
        localSnapshots = localSnapshots.filter { $0.key.id != accountID }
        localIdentities = localIdentities.filter { $0.key.id != accountID }
        failures = failures.filter { $0.id != accountID }
        attemptedAt = attemptedAt.filter { $0.key.id != accountID }
        pendingRefresh = pendingRefresh.filter { $0.id != accountID }
        awaitingQuota = awaitingQuota.filter { $0.id != accountID }
        if removeCache, let home = homes[accountID] {
            persistedSnapshots[home] = nil
            loadedHomes.remove(home)
            loadingHomes[home] = nil
            if let persistence { enqueuePersistence { try persistence.remove(home: home) } }
        }
    }

    /// 종료 시 이전 요청·메모리만 정리하고 디스크의 정상 조회 결과 보존
    public func invalidateAll() {
        persistenceGeneration += 1
        for operation in operations.values { operation.task.cancel() }
        operations.removeAll(); snapshots.removeAll(); failures.removeAll(); attemptedAt.removeAll()
        pendingRefresh.removeAll(); awaitingQuota.removeAll()
        offlineSince = nil
        localSnapshots.removeAll(); localIdentities.removeAll()
        persistedSnapshots.removeAll(); loadedHomes.removeAll(); loadingHomes.removeAll(); currentAccounts.removeAll()
    }
}
