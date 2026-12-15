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
        let ownerKey: String?

        /// 계정 슬롯과 설정 세대로 식별자 생성
        init(_ account: AccountSnapshot) {
            id = account.id
            provider = account.provider
            connectionID = account.connectionID
            generation = account.configurationGeneration
            email = account.email
            planType = account.planType
            ownerKey = account.ownerKey
        }
    }

    @Published private var results: [Key: UsageWindowProbePresentationResult] = [:]
    @Published private var lastStartedAtByAccount: [Key: Date] = [:]
    @Published private var tasks: [Key: Operation] = [:]

    public func runAutomatic(for account: AccountSnapshot, runner: @escaping UsageWindowProbeRunner) async -> UsageWindowProbePresentationResult {
        var completed: UsageWindowProbePresentationResult?
        guard let task = start(for: account, automatic: true, onFinish: { completed = $0 }, runner: runner) else {
            let now = Date()
            return .init(result: .init(accountID: account.id, status: .failure, startedAt: now, completedAt: now, failureCategory: .alreadyRunning))
        }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled, let value = completed else {
            let now = Date()
            return .init(result: .init(accountID: account.id, status: .cancelled, startedAt: now, completedAt: now))
        }
        return value
    }

    @Published private var confirming: Set<Key> = []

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

    /// 현재 수동 실행의 전송 완료·시각 확인 단계 반영
    public func markConfirming(for account: AccountSnapshot) {
        if let key = operationKey(for: account) { confirming.insert(key) }
    }

    /// 팝오버 재진입에도 유지되는 현재 요청의 시작 시각 조회
    package func startedAt(for account: AccountSnapshot) -> Date? {
        operationKey(for: account).flatMap { tasks[$0]?.startedAt }
    }

    /// 버튼 실행 시각의 메모리 조회; 완료·팝오버 닫기 이후에도 유지
    package func lastStartedAt(for account: AccountSnapshot) -> Date? {
        lastStartedAtByAccount[Key(account)]
    }

    /// 현재 계정 설정에 속한 마지막 실행 결과 반환
    package func presentation(for account: AccountSnapshot) -> UsageWindowProbePresentationResult? {
        results[Key(account)]
    }

    /// 중복 실행 방지 및 화면 취소와 독립적인 Ping·한도 재조회 실행
    @discardableResult
    package func start(for account: AccountSnapshot, automatic: Bool = false,
                       onFinish: (@MainActor (UsageWindowProbePresentationResult) -> Void)? = nil,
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
        let previous = (result: results[key], time: lastStartedAtByAccount[key])
        results[key] = nil
        lastStartedAtByAccount = lastStartedAtByAccount.filter { $0.key.id != key.id || $0.key == key }
        lastStartedAtByAccount[key] = startedAt
        let task = Task { @MainActor in
            defer {
                if tasks[key]?.id == operationID {
                    confirming.remove(key)
                    tasks[key] = nil
                }
            }
            let presentation = await DiagnosticLogContext.$operationID.withValue(operationID) {
                await runner(account)
            }
            guard !Task.isCancelled else {
                logger.record(.probeResultDiscarded, operationID: operationID, accountID: account.id,
                              fields: [.reason: .identifier("cancelled")])
                return
            }
            if presentation.result.accountID == account.id, presentation.isCurrentAccount {
                onFinish?(presentation)
                // A preflight skip did not send a request. Keep the last actual send intact.
                if automatic && presentation.result.isCancelled {
                    results[key] = previous.result
                    lastStartedAtByAccount[key] = previous.time
                    return
                }
                let resultKey: Key
                if let refreshed = presentation.refreshedAccount, account.acceptsIdentity(of: refreshed) {
                    resultKey = Key(refreshed)
                } else {
                    resultKey = key
                }
                results[resultKey] = presentation
                lastStartedAtByAccount[resultKey] = startedAt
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
        lastStartedAtByAccount = lastStartedAtByAccount.filter { $0.key.id != accountID }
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
