import QuotaCore
// 목적: 상세 화면 수명과 독립적인 계정별 초기화 갱신 관리
// 이용처: 계정 상세의 실행 상태와 결과 복원
// 사용방법: start 호출 후 isRunning·presentation 조회
import Combine
import Foundation

/// 계정 전환과 팝오버 닫기 이후에도 갱신 작업과 결과 유지
@MainActor
public final class UsageWindowProbeStore: ObservableObject {

    /// 경로·로그인·구독 변경 전후의 동일 슬롯 작업과 결과 분리
    private struct Key: Hashable {
        let id: String
        let provider: ProviderID
        let connectionID: UUID?
        let generation: Int
        let email: String?
        let planType: String?
        let login: String?

        /// 계정 슬롯과 설정 세대로 식별자 생성
        init(_ account: AccountSnapshot) {
            id = account.id
            provider = account.provider
            connectionID = account.connectionID
            generation = account.configurationGeneration
            email = account.email
            planType = account.planType
            login = account.verifiedLoginID
        }
    }

    @Published private var results: [Key: UsageWindowProbePresentationResult] = [:]
    @Published private var restored: [UUID: StoredPing] = [:]
    @Published private var notices: [Key: String] = [:]
    @Published private var persistenceErrors = Set<UUID>()
    @Published private var readFailures = Set<UUID>()
    @Published private var cleanupFailed = false
    @Published private var tasks: [Key: Operation] = [:]
    @Published private var confirming: Set<Key> = []

    private let repository: (any PingHistoryRepository)?
    @Published private var connections: Set<UUID>?
    private var persistence: Task<Void, Never>?

    public init() { repository = nil }

    package init(repository: any PingHistoryRepository) { self.repository = repository }

    /// Called only for committed settings. A temporary logout must not prune a connection.
    package func configure(slots: [Slot]) {
        let ids = Set(slots.compactMap { $0.connection?.id })
        guard let repository, ids != connections || cleanupFailed else { return }
        connections = ids
        for (key, operation) in tasks where key.connectionID.map(ids.contains) == false {
            operation.task.cancel()
            tasks[key] = nil
            confirming.remove(key)
        }
        results = results.filter { $0.key.connectionID.map(ids.contains) == true }
        notices = notices.filter { $0.key.connectionID.map(ids.contains) == true }
        restored = restored.filter { ids.contains($0.key) }
        persistenceErrors.formIntersection(ids)
        readFailures.formIntersection(ids)
        let previous = persistence
        persistence = Task { [weak self] in
            await previous?.value
            do {
                try await DatabaseWorkQueue.perform { try repository.prune(keeping: ids) }
                self?.cleanupFailed = false
            } catch {
                self?.cleanupFailed = true
            }
        }
    }

    /// A detail may open before the updater has committed its settings.
    package func historyConnection(for account: AccountSnapshot) -> UUID? {
        guard let id = account.connectionID, connections?.contains(id) == true else { return nil }
        return id
    }

    /// Read only this connection, on detail entry. Never contact a provider to fill a gap.
    package func loadHistory(for account: AccountSnapshot) async {
        guard let repository, let id = historyConnection(for: account) else { return }
        await persistence?.value
        guard !Task.isCancelled, connections?.contains(id) == true else { return }
        do {
            let saved = try await DatabaseWorkQueue.perform { try repository.latest(for: id) }
            guard !Task.isCancelled, connections?.contains(id) == true else { return }
            // A delayed read of the initial send must not undo a subsequent confirmation.
            if let saved, restored[id].map({ $0.executedAt >= saved.executedAt }) != true {
                restored[id] = saved
            }
            readFailures.remove(id)
        } catch {
            if !Task.isCancelled, connections?.contains(id) == true { readFailures.insert(id) }
        }
    }

    package func waitForPersistence() async { await persistence?.value }

    package func notice(for account: AccountSnapshot) -> String? {
        if let message = notices[Key(account)] { return message }
        if let id = account.connectionID, persistenceErrors.contains(id) {
            return "Ping 이력을 저장하지 못했습니다."
        }
        if let id = account.connectionID, readFailures.contains(id) {
            return "Ping 이력을 읽지 못했습니다.\n계정 상세를 다시 열어 주세요."
        }
        return cleanupFailed ? "연결을 해제한 계정의 Ping 이력을 정리하지 못했습니다." : nil
    }

    private func record(_ value: UsageWindowProbePresentationResult, for account: AccountSnapshot) {
        let key = Key(account)
        guard let started = value.result.executedAt else { return }
        if let last = presentation(for: account)?.result.executedAt, last > started { return }
        results = results.filter { $0.key.id != account.id || $0.key == key }
        results[key] = value
        notices[key] = nil
        guard let id = account.connectionID, let repository, connections?.contains(id) == true,
              let ping = StoredPing(account: account, result: value.result, refreshed: value.quotaRefreshSucceeded,
                                    primary: value.resetConfirmation?.primary, secondary: value.resetConfirmation?.secondary)
        else { return }
        let previous = persistence
        persistence = Task { [weak self] in
            await previous?.value
            do {
                try await DatabaseWorkQueue.perform { try repository.save(ping, for: id) }
                guard let self, self.connections?.contains(id) == true else { return }
                self.restored[id] = ping
                self.persistenceErrors.remove(id)
                self.readFailures.remove(id)
            } catch {
                if self?.connections?.contains(id) == true { self?.persistenceErrors.insert(id) }
            }
        }
    }

    /// 취소 후 재시작된 동일 계정 작업의 완료 처리 격리
    private struct Operation {
        let id: UUID
        let account: AccountSnapshot
        let task: Task<Void, Never>
        let startedAt: Date
        let logger: any DiagnosticSink
    }

    /// 현재 계정 설정에 속한 실행 상태 반환
    package func isRunning(for account: AccountSnapshot) -> Bool {
        operationKey(for: account) != nil
    }

    /// 최초 식별 정보 보완 중에도 동일 슬롯의 진행 작업 연결 유지
    private func operationKey(for account: AccountSnapshot) -> Key? {
        let key = Key(account)
        if tasks[key] != nil { return key }
        return tasks.first { $0.value.account.acceptsIdentity(of: account) }?.key
    }

    /// 전송 완료 이후 추가 한도 조회 중인 계정 상태 반환
    package func isConfirming(for account: AccountSnapshot) -> Bool {
        operationKey(for: account).map { confirming.contains($0) } ?? false
    }

    /// Commit a sent request before the optional reset-time checks can be interrupted.
    public func markConfirming(for account: AccountSnapshot, sent: UsageWindowProbeResult? = nil) {
        guard let key = operationKey(for: account), let operation = tasks[key] else { return }
        if let sent {
            // A stop after a real send must not erase it or attribute it to a replacement task.
            guard DiagnosticLogContext.operationID == operation.id, sent.accountID == account.id, sent.isSuccess else { return }
            record(.init(result: sent), for: account)
        }
        if !Task.isCancelled { confirming.insert(key) }
    }

    /// 팝오버 재진입에도 유지되는 현재 요청의 시작 시각 조회
    package func startedAt(for account: AccountSnapshot) -> Date? {
        operationKey(for: account).flatMap { tasks[$0]?.startedAt }
    }

    /// Preflight and button click times are not executions.
    package func lastStartedAt(for account: AccountSnapshot) -> Date? {
        presentation(for: account)?.result.executedAt
    }

    /// 현재 계정 설정에 속한 마지막 실행 결과 반환
    package func presentation(for account: AccountSnapshot) -> UsageWindowProbePresentationResult? {
        let live = results[Key(account)]
        guard let id = account.connectionID, let saved = restored[id] else { return live }
        if let executed = live?.result.executedAt, executed >= saved.executedAt { return live }
        return saved.presentation(for: account) ?? live
    }

    /// Share the manual operation gate, but preserve cancellation from the automatic coordinator.
    public func runAutomatic(for account: AccountSnapshot, runner: @escaping UsageWindowProbeRunner) async -> UsageWindowProbePresentationResult {
        func cancelled() -> UsageWindowProbePresentationResult {
            let now = Date()
            return .init(result: .init(accountID: account.id, status: .cancelled, startedAt: now, completedAt: now))
        }
        guard !Task.isCancelled, account.status != .offline else { return cancelled() }
        var outcome: UsageWindowProbePresentationResult?
        guard let task = start(for: account, automatic: true, runner: { account in
            let value = await runner(account)
            outcome = value
            return value
        }) else {
            let now = Date()
            return .init(result: .init(accountID: account.id, status: .failure, startedAt: now, completedAt: now,
                                       failureCategory: isRunning(for: account) ? .alreadyRunning : .notConfigured))
        }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return outcome ?? cancelled()
    }

    /// 중복 실행 방지 및 화면 취소와 독립적인 Ping·한도 재조회 실행
    @discardableResult
    package func start(for account: AccountSnapshot, automatic: Bool = false,
                       runner: @escaping UsageWindowProbeRunner) -> Task<Void, Never>? {
        let key = Key(account)
        let operationID = UUID()
        let logger = DiagnosticLogContext.active
        var initialFields = DiagnosticLogContext.resetFields(before: account)
        initialFields[.generation] = .integer(key.generation)
        logger.record(.probeRequested, operationID: operationID, accountID: account.id, fields: initialFields)
        let alreadyRunning = isRunning(for: account)
        guard AccountDashboardActionState.canRunProbe(account: account, isRunning: alreadyRunning) else {
            logger.record(.probeRejected, operationID: operationID, accountID: account.id,
                          fields: [.reason: .identifier(alreadyRunning ? "already_running" : "not_configured")])
            return nil
        }
        let startedAt = Date()
        notices[key] = nil
        let task = Task { @MainActor in
            defer {
                if tasks[key]?.id == operationID {
                    confirming.remove(key)
                    tasks[key] = nil
                }
            }
            guard !Task.isCancelled else { return }
            let presentation = await DiagnosticLogContext.$operationID.withValue(operationID) {
                await runner(account)
            }
            // Cancellation can race the CLI's terminal response. Never accept a revoked task.
            guard tasks[key]?.id == operationID, !Task.isCancelled || presentation.result.executedAt != nil else {
                logger.record(.probeResultDiscarded, operationID: operationID, accountID: account.id,
                              fields: [.reason: .identifier("cancelled")])
                return
            }
            if presentation.result.accountID == account.id, presentation.isCurrentAccount,
               presentation.refreshedAccount.map({ account.acceptsIdentity(of: $0) }) ?? true {
                let resolved = presentation.refreshedAccount ?? account
                if presentation.result.executedAt != nil {
                    record(presentation, for: resolved)
                } else if !automatic && !presentation.result.isCancelled {
                    notices[Key(resolved)] = presentation.result.isSuccess
                        ? "Ping 실행 시각을 확인하지 못했습니다."
                        : "실행 전 오류 · \(presentation.failureCategory?.displayReason ?? "전송 실패")"
                }
                var fields: [DiagnosticField: DiagnosticValue] = [
                    .generation: .integer(key.generation),
                    .status: .identifier(presentation.result.status.rawValue),
                ]
                if let date = presentation.primaryResetBefore { fields[.primaryResetBefore] = .timestamp(date) }
                if let date = presentation.primaryResetAfter { fields[.primaryResetAfter] = .timestamp(date) }
                if let date = presentation.secondaryResetBefore { fields[.secondaryResetBefore] = .timestamp(date) }
                if let date = presentation.secondaryResetAfter { fields[.secondaryResetAfter] = .timestamp(date) }
                if let succeeded = presentation.quotaRefreshSucceeded { fields[.applied] = .boolean(succeeded) }
                let reason: String
                if presentation.result.isCancelled { reason = "cancelled" }
                else if !presentation.result.isSuccess { reason = "probe_failed" }
                else if presentation.quotaRefreshSucceeded != true { reason = "quota_refresh_failed" }
                else if presentation.resetConfirmation?.primary == .notApplicable {
                    if presentation.secondaryResetAfter == nil { reason = "secondary_reset_missing" }
                    else if presentation.secondaryResetBefore == presentation.secondaryResetAfter { reason = "reset_times_unchanged" }
                    else { reason = "reset_times_changed" }
                }
                else if presentation.primaryResetAfter == nil { reason = "primary_reset_missing" }
                else if presentation.primaryResetBefore == presentation.primaryResetAfter,
                        presentation.secondaryResetBefore == presentation.secondaryResetAfter {
                    reason = "reset_times_unchanged"
                } else { reason = "reset_times_changed" }
                fields[.reason] = .identifier(reason)
                logger.record(.probeResultApplied, operationID: operationID, accountID: account.id,
                              fields: fields)
            } else {
                logger.record(.probeResultDiscarded, operationID: operationID, accountID: account.id,
                              fields: [.reason: .identifier("account_changed")])
            }
        }
        tasks[key] = Operation(id: operationID, account: account, task: task, startedAt: startedAt, logger: logger)
        return task
    }

    /// 앱 종료 시 진행 중 Ping·한도 조회 취소 및 늦은 응답 반영 방지
    public func invalidate(accountID: String) {
        for (key, operation) in tasks where key.id == accountID {
            operation.task.cancel()
            tasks[key] = nil
        }
        confirming = confirming.filter { $0.id != accountID }
        results = results.filter { $0.key.id != accountID }
        notices = notices.filter { $0.key.id != accountID }
    }

    public func cancelAll() {
        for (key, operation) in tasks {
            operation.logger.record(
                .probeCancelled, operationID: operation.id, accountID: key.id,
                fields: [.generation: .integer(key.generation)]
            )
            operation.task.cancel()
        }
        tasks.removeAll()
        confirming.removeAll()
    }
}
