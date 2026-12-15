import QuotaCore
import QuotaInfrastructure
import Foundation
/// A quota snapshot containing the rolling five-hour primary quota and the
/// overall secondary quota when the server supplies it.
public struct CodexQuota: Equatable, Sendable {
    var ownerKey: String?
    var loginRevision: String?
    public var usageAccess: CodexUsageAccess?
    var hasQuotaWindows = true
    public var primaryWindowMinutes: Double?
    public var secondaryWindowMinutes: Double?
    public let resetCredits: RateLimitResetCredits?
    public let email: String?
    public let planType: String?
    public let primaryResetAt: Date?
    public let secondaryResetAt: Date?
    let primaryWindowIsOverall: Bool
    private let normalizedPrimaryUsedPercent: Double
    private let normalizedSecondaryUsedPercent: Double?

    public var primaryUsedPercent: Double { normalizedPrimaryUsedPercent }
    public var primaryRemainingPercent: Double { AccountSnapshot.clampPercent(100 - normalizedPrimaryUsedPercent) }
    public var secondaryUsedPercent: Double? { normalizedSecondaryUsedPercent }
    public var secondaryRemainingPercent: Double? {
        normalizedSecondaryUsedPercent.map { AccountSnapshot.clampPercent(100 - $0) }
    }

    public var usedPercent: Double { primaryUsedPercent }
    public var remainingPercent: Double { primaryRemainingPercent }
    public var resetAt: Date? { primaryResetAt }

    public init(
        email: String? = nil,
        planType: String? = nil,
        primaryUsedPercent: Double,
        secondaryUsedPercent: Double? = nil,
        primaryResetAt: Date? = nil,
        secondaryResetAt: Date? = nil,
        resetCredits: RateLimitResetCredits? = nil
    ) {
        self.init(
            email: email,
            planType: planType,
            primaryUsedPercent: primaryUsedPercent,
            primaryWindowIsOverall: false,
            secondaryUsedPercent: secondaryUsedPercent,
            primaryResetAt: primaryResetAt,
            secondaryResetAt: secondaryResetAt,
            resetCredits: resetCredits
        )
    }

    init(
        email: String? = nil,
        planType: String? = nil,
        primaryUsedPercent: Double,
        primaryWindowIsOverall: Bool,
        secondaryUsedPercent: Double? = nil,
        primaryResetAt: Date? = nil,
        secondaryResetAt: Date? = nil,
        resetCredits: RateLimitResetCredits? = nil
    ) {
        self.resetCredits = resetCredits
        self.email = email
        self.planType = planType
        self.primaryResetAt = primaryResetAt
        self.secondaryResetAt = secondaryResetAt
        self.primaryWindowIsOverall = primaryWindowIsOverall
        self.normalizedPrimaryUsedPercent = AccountSnapshot.clampPercent(primaryUsedPercent)
        self.normalizedSecondaryUsedPercent = secondaryUsedPercent.map(AccountSnapshot.clampPercent)
    }

    public init(
        email: String? = nil,
        planType: String? = nil,
        usedPercent: Double,
        resetAt: Date? = nil
    ) {
        self.init(
            email: email,
            planType: planType,
            primaryUsedPercent: usedPercent,
            secondaryUsedPercent: usedPercent,
            primaryResetAt: resetAt,
            secondaryResetAt: resetAt
        )
    }
}

public typealias CodexProcessFactory = @Sendable () -> any CodexProcessTransport

/// Queries one account through the Codex app-server JSON-line protocol.
public struct CodexQuotaService: Sendable {
    public static let overallTimeout: TimeInterval = 12

    /// 확인된 단일 사용 시도 실행; 응답 유실 시 동일 키로만 재시도
    public func consumeResetCredit(
        for config: AccountConfig, creditID: String, idempotencyKey: String, expectedEmail: String?
    ) async -> Result<ResetCreditOutcome, CodexQuotaServiceError> {
        await Task.detached {
            self.consumeResetCreditSync(for: config, creditID: creditID, idempotencyKey: idempotencyKey, expectedEmail: expectedEmail)
        }.value
    }

    /// 계정별 app-server 초기화 후 선택 리셋권 사용 요청 1회 전송
    func consumeResetCreditSync(
        for config: AccountConfig, creditID: String, idempotencyKey: String, expectedEmail: String?
    ) -> Result<ResetCreditOutcome, CodexQuotaServiceError> {
        guard config.isConfigured else { return .failure(.notConfigured) }
        guard !creditID.isEmpty, !idempotencyKey.isEmpty else {
            return .failure(.protocolError("리셋권 식별자 또는 요청 키가 없습니다."))
        }
        guard FileManager.default.fileExists(atPath: config.authFile.path) else { return .failure(.loginRequired) }
        guard let executable = locator.locate() else { return .failure(.codexNotFound) }
        let deadline = Date().addingTimeInterval(Self.overallTimeout)
        let process = processFactory()
        defer { process.terminate(until: deadline) }
        do {
            try process.launch(executable: executable, home: config.home)
            try process.send(CodexProtocol.initializeRequest)
            guard let response = try process.readResponses(for: [0], until: deadline)[0] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(response, requestName: "initialize")
            try process.send(CodexRequest(method: "initialized", params: .object([:])))
            try process.send(CodexRequest(id: 1, method: "account/read", params: .object(["refreshToken": .bool(false)])))
            guard let identity = try process.readResponses(for: [1], until: deadline)[1] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(identity, requestName: "account/read")
            guard let expectedEmail, !expectedEmail.isEmpty,
                  identity.result?.objectValue?["account"]?.objectValue?["email"]?.stringValue?.lowercased() == expectedEmail.lowercased()
            else { throw CodexQuotaServiceError.accountChanged }
            try process.send(CodexRequest(id: 3, method: "account/rateLimitResetCredit/consume", params: .object([
                "creditId": .string(creditID), "idempotencyKey": .string(idempotencyKey),
            ])))
            guard let response = try process.readResponses(for: [3], until: deadline)[3] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(response, requestName: "account/rateLimitResetCredit/consume")
            guard let raw = response.result?.objectValue?["outcome"]?.stringValue,
                  let outcome = ResetCreditOutcome(rawValue: raw) else {
                throw CodexQuotaServiceError.malformedResponse("리셋권 사용 결과를 확인할 수 없습니다.")
            }
            return .success(outcome)
        } catch let error as CodexQuotaServiceError {
            return .failure(error)
        } catch let error as CodexProcessError {
            return .failure(map(error))
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
    }

    private let locator: any CodexLocating
    private let processFactory: CodexProcessFactory

    public init(
        locator: any CodexLocating = CodexLocator(),
        processFactory: @escaping CodexProcessFactory = { CodexProcess() }
    ) {
        self.locator = locator
        self.processFactory = processFactory
    }

    /// 호출자 취소를 detached 조회와 transport에 전달
    public func fetch(for config: AccountConfig) async -> Result<CodexQuota, CodexQuotaServiceError> {
        await report(for: config).result
    }

    private struct Identity: Sendable {
        let email: String
        let plan: String?
        let ownerKey: String?
        let loginRevision: String?
    }

    private struct Report: Sendable {
        var result: Result<CodexQuota, CodexQuotaServiceError>
        var identity: Identity?
    }

    private func report(for config: AccountConfig) async -> Report {
        if Task.isCancelled { return Report(result: .failure(.cancelled)) }
        let cancellation = CodexQuotaFetchCancellation()
        let execution = Task.detached(priority: nil) {
            self.reportSync(for: config, cancellation: cancellation)
        }
        return await withTaskCancellationHandler {
            let result = await execution.value
            return Task.isCancelled ? Report(result: .failure(.cancelled)) : result
        } onCancel: {
            execution.cancel()
            cancellation.cancel()
        }
    }

    /// Synchronous core used by the async wrapper and deterministic transport tests.
    public func fetchSync(for config: AccountConfig) -> Result<CodexQuota, CodexQuotaServiceError> {
        reportSync(for: config, cancellation: nil).result
    }

    private func reportSync(for config: AccountConfig, cancellation: CodexQuotaFetchCancellation?) -> Report {
        var identity: Identity?
        let result = fetchSync(for: config, cancellation: cancellation, identity: &identity)
        // The limits request can fail after account/read succeeded. Never reuse a stale login.
        if let identity, identity.loginRevision != config.loginRevision, cancellation?.isCancelled != true {
            return Report(result: .failure(.accountChanged))
        }
        return Report(result: result, identity: identity)
    }

    /// 취소 token을 확인하며 동기 프로토콜 조회 수행
    private func fetchSync(
        for config: AccountConfig,
        cancellation: CodexQuotaFetchCancellation?,
        identity: inout Identity?
    ) -> Result<CodexQuota, CodexQuotaServiceError> {
        guard cancellation?.isCancelled != true else { return .failure(.cancelled) }
        guard config.isConfigured else {
            return .failure(.notConfigured)
        }
        guard FileManager.default.fileExists(atPath: config.authFile.path) else {
            return .failure(.loginRequired)
        }
        guard let executable = locator.locate() else {
            return .failure(.codexNotFound)
        }

        let deadline = Date().addingTimeInterval(Self.overallTimeout)
        let process = processFactory()
        cancellation?.install(process)
        defer { process.terminate(until: deadline) }
        guard cancellation?.isCancelled != true else { return .failure(.cancelled) }

        do {
            try process.launch(executable: executable, home: config.home)

            // The initialize request is deliberately sent alone. Some app-server
            // versions do not process later requests until its response is read.
            try process.send(CodexProtocol.initializeRequest)
            let initializeResponses = try process.readResponses(for: [0], until: deadline)
            guard let initializeResponse = initializeResponses[0] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(initializeResponse, requestName: "initialize")

            // Read identity before requesting limits so a timeout cannot discard a verified account.
            let revision = config.loginRevision
            for request in CodexProtocol.accountRequests { try process.send(request) }
            guard let accountResponse = try process.readResponses(for: [1], until: deadline)[1] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(accountResponse, requestName: "account/read")
            if let account = accountResponse.result?.objectValue?["account"]?.objectValue,
               let email = account["email"]?.stringValue, !email.isEmpty {
                identity = Identity(email: email, plan: account["planType"]?.stringValue,
                                    ownerKey: Self.owner(accountResponse), loginRevision: revision)
            }
            if cancellation?.isCancelled == true { throw CodexProcessError.cancelled }
            try process.send(CodexProtocol.rateLimitsRequest)
            guard let rateLimitsResponse = try process.readResponses(for: [2], until: deadline)[2] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(rateLimitsResponse, requestName: "account/rateLimits/read")

            if cancellation?.isCancelled == true { throw CodexProcessError.cancelled }
            var value = try parseQuota(accountResponse: accountResponse, rateLimitsResponse: rateLimitsResponse)
            guard config.loginRevision == revision else {
                identity = nil
                return .failure(.accountChanged)
            }
            value.loginRevision = revision
            value.ownerKey = Self.owner(accountResponse)
            return .success(value)
        } catch let error as CodexQuotaServiceError {
            return .failure(cancellation?.isCancelled == true ? .cancelled : error)
        } catch let error as CodexProcessError {
            return .failure(cancellation?.isCancelled == true ? .cancelled : map(error))
        } catch {
            return .failure(cancellation?.isCancelled == true ? .cancelled : .transport(error.localizedDescription))
        }
    }

    /// 할당량 조회와 독립된 읽기 전용 계정 토큰 요청 및 취소 전파
    public func fetchTokenUsage(for config: AccountConfig) async -> Result<AccountTokenUsage, CodexQuotaServiceError> {
        if Task.isCancelled { return .failure(.cancelled) }
        let cancellation = CodexQuotaFetchCancellation()
        let execution = Task.detached { self.fetchTokenUsageSync(for: config, cancellation: cancellation) }
        return await withTaskCancellationHandler {
            let result = await execution.value
            return Task.isCancelled ? .failure(.cancelled) : result
        } onCancel: {
            execution.cancel()
            cancellation.cancel()
        }
    }

    /// 초기화 완료 후 토큰 RPC 한 번만 전송; 기존 할당량 경로와 수명 분리
    func fetchTokenUsageSync(
        for config: AccountConfig, cancellation: CodexQuotaFetchCancellation? = nil
    ) -> Result<AccountTokenUsage, CodexQuotaServiceError> {
        guard cancellation?.isCancelled != true else { return .failure(.cancelled) }
        guard config.isConfigured else { return .failure(.notConfigured) }
        guard FileManager.default.fileExists(atPath: config.authFile.path) else { return .failure(.loginRequired) }
        guard let executable = locator.locate() else { return .failure(.codexNotFound) }
        let deadline = Date().addingTimeInterval(Self.overallTimeout)
        let process = processFactory()
        cancellation?.install(process)
        defer { process.terminate(until: deadline) }
        do {
            guard cancellation?.isCancelled != true else { throw CodexProcessError.cancelled }
            try process.launch(executable: executable, home: config.home)
            try process.send(CodexProtocol.initializeRequest)
            guard let response = try process.readResponses(for: [0], until: deadline)[0] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(response, requestName: "initialize")
            try process.send(CodexRequest(method: "initialized", params: .object([:])))
            try process.send(CodexRequest(id: 1, method: "account/read", params: .object(["refreshToken": .bool(false)])))
            try process.send(CodexRequest(id: 4, method: "account/usage/read"))
            let responses = try process.readResponses(for: [1, 4], until: deadline)
            guard let accountResponse = responses[1], let response = responses[4] else {
                throw CodexQuotaServiceError.timeout
            }
            try validateResponse(accountResponse, requestName: "account/read")
            try validateResponse(response, requestName: "account/usage/read")
            guard cancellation?.isCancelled != true else { throw CodexProcessError.cancelled }
            guard let result = response.result else { throw CodexQuotaServiceError.malformedResponse("Missing usage result") }
            let email = accountResponse.result?.objectValue?["account"]?.objectValue?["email"]?.stringValue
            var usage = try AccountTokenUsage(result: result, accountEmail: email)
            usage.ownerKey = Self.owner(accountResponse)
            return .success(usage)
        } catch let error as CodexQuotaServiceError { return .failure(error) }
        catch let error as CodexProcessError { return .failure(map(error)) }
        catch { return .failure(.transport(error.localizedDescription)) }
    }

    /// 계정 상태 조회와 호출자 취소 전파
    public func state(for config: AccountConfig) async -> AccountSnapshot {
        let result = await report(for: config)
        guard !Task.isCancelled else { return AccountSnapshot.loading(id: config.id) }
        return state(from: result, for: config)
    }

    public func stateSync(for config: AccountConfig) -> AccountSnapshot {
        state(from: reportSync(for: config, cancellation: nil), for: config)
    }

    /// 취소된 조회는 이전 실패 상태를 새 결과처럼 보이지 않도록 loading으로 반환
    private func state(
        from report: Report,
        for config: AccountConfig
    ) -> AccountSnapshot {
        switch report.result {
        case let .success(quota):
            let primaryIsOverall = quota.primaryWindowIsOverall
            var state = AccountSnapshot(
                id: config.id,
                email: quota.email,
                planType: quota.planType,
                primaryUsedPercent: primaryIsOverall || !quota.hasQuotaWindows ? nil : quota.primaryUsedPercent,
                secondaryUsedPercent: primaryIsOverall
                    ? quota.secondaryUsedPercent ?? quota.primaryUsedPercent
                    : quota.secondaryUsedPercent,
                primaryResetAt: primaryIsOverall ? nil : quota.primaryResetAt,
                secondaryResetAt: primaryIsOverall
                    ? quota.secondaryResetAt ?? quota.primaryResetAt
                    : quota.secondaryResetAt,
                primaryWindowMinutes: primaryIsOverall ? nil : quota.primaryWindowMinutes,
                secondaryWindowMinutes: quota.secondaryWindowMinutes,
                resetCredits: quota.resetCredits,
                lastUpdated: Date(),
                status: quota.usageAccess?.isBlocked == true ? .error : .normal,
                errorMessage: quota.usageAccess?.message
            )
            state.hasNoFixedLimit = !quota.hasQuotaWindows && quota.usageAccess?.isBlocked != true
            state.ownerKey = quota.ownerKey
            state.loginRevision = quota.loginRevision
            state.codexUsageAccess = quota.usageAccess
            return state
        case let .failure(error):
            if error == .notConfigured {
                return AccountSnapshot.notConfigured(id: config.id)
            }
            if error == .cancelled {
                return AccountSnapshot.loading(id: config.id)
            }
            let status: AccountStatus
            switch error {
            case .notConfigured:
                // Handled above so the presentation state does not carry an
                // error message for a deliberate empty settings slot.
                status = .notConfigured
            case .loginRequired, .accountChanged:
                status = .loginRequired
            case .codexNotFound:
                status = .codexNotFound
            case .timeout:
                status = .timeout
            case .processCrashed, .malformedResponse, .protocolError, .transport, .cancelled:
                status = .error
            }
            var state = AccountSnapshot(
                id: config.id,
                email: report.identity?.email, planType: report.identity?.plan,
                status: status,
                errorMessage: error.localizedDescription
            )
            if status == .timeout || status == .error {
                state.ownerKey = report.identity?.ownerKey
                state.loginRevision = report.identity?.loginRevision
            }
            return state
        }
    }

    private func validateResponse(_ message: CodexMessage, requestName: String) throws {
        if message.containsError {
            guard let error = message.error else {
                throw CodexQuotaServiceError.malformedResponse("Invalid error object for \(requestName)")
            }
            throw CodexQuotaServiceError.protocolError(
                error.message ?? "Request \(requestName) failed"
            )
        }
        guard message.hasResult else {
            throw CodexQuotaServiceError.malformedResponse("Missing result for \(requestName)")
        }
    }

    private static func owner(_ response: CodexMessage) -> String? {
        let fields = response.result?.objectValue
        return SessionOwner.key(user: fields?["userId"]?.stringValue,
            workspace: fields?["workspaceRouting"]?.objectValue?["chatgptAccountId"]?.stringValue)
    }

    private func parseQuota(
        accountResponse: CodexMessage,
        rateLimitsResponse: CodexMessage
    ) throws -> CodexQuota {
        var email: String?
        var planType: String?

        if let accountValue = accountResponse.result?.objectValue?["account"], accountValue != .null {
            guard let account = accountValue.objectValue else {
                throw CodexQuotaServiceError.malformedResponse("account is not an object")
            }
            email = account["email"]?.stringValue
            planType = account["planType"]?.stringValue
        }

        guard let result = rateLimitsResponse.result?.objectValue else {
            throw CodexQuotaServiceError.malformedResponse("Missing rate limit result")
        }
        let bucket = selectedCodexLimits(in: result)
        let limits = bucket ?? [:]
        planType = limits["planType"]?.stringValue ?? planType
        let access = CodexUsageAccess.parse(result: result, limits: limits)
        let candidates = [
            classifyLimit(
                key: "primary",
                values: limits["primary"]?.objectValue
            ),
            classifyLimit(
                key: "secondary",
                values: limits["secondary"]?.objectValue
            ),
        ].compactMap { $0 }
        let primary = selectLimit(candidates, window: .primary)
        let secondary = selectLimit(candidates, window: .secondary)
        guard let selected = primary ?? secondary,
              let selectedUsedPercent = finiteUsedPercent(in: selected.values) else {
            // Do not interpret unknown or missing fields as an affirmative no-limit response.
            let flexible = ["enterprise", "ent26", "edu", "enterprise_cbp_usage_based", "self_serve_business_usage_based"]
            let empty = limits["primary"] == .null && limits["secondary"] == .null
            if access.isBlocked || (empty && flexible.contains(planType?.lowercased() ?? "")) {
                var blocked = CodexQuota(email: email, planType: planType, primaryUsedPercent: 0,
                    resetCredits: RateLimitResetCredits.parse(result["rateLimitResetCredits"]))
                blocked.hasQuotaWindows = false
                blocked.usageAccess = access
                return blocked
            }
            throw CodexQuotaServiceError.malformedResponse("Missing rateLimits.primary.usedPercent")
        }

        var quota = CodexQuota(
            email: email,
            planType: planType,
            primaryUsedPercent: selectedUsedPercent,
            primaryWindowIsOverall: primary == nil && secondary != nil,
            secondaryUsedPercent: secondary.flatMap { finiteUsedPercent(in: $0.values) },
            primaryResetAt: primary.flatMap { resetDate(in: $0.values) },
            secondaryResetAt: secondary.flatMap { resetDate(in: $0.values) },
            resetCredits: RateLimitResetCredits.parse(result["rateLimitResetCredits"])
        )
        quota.primaryWindowMinutes = primary?.values["windowDurationMins"]?.numberValue
        quota.secondaryWindowMinutes = secondary?.values["windowDurationMins"]?.numberValue
        quota.usageAccess = access
        return quota
    }

    private struct ClassifiedLimit {
        let window: QuotaWindow.Kind
        let values: [String: CodexJSONValue]
        let usesExplicitDuration: Bool
    }

    private func classifyLimit(
        key: String,
        values: [String: CodexJSONValue]?
    ) -> ClassifiedLimit? {
        guard let values else { return nil }
        if let duration = values["windowDurationMins"]?.numberValue {
            guard duration.isFinite, duration > 0, duration <= Double(Int32.max), duration.rounded() == duration else { return nil }
            if duration == 300 {
                return ClassifiedLimit(window: .primary, values: values, usesExplicitDuration: true)
            }
            if duration == 10080 {
                return ClassifiedLimit(window: .secondary, values: values, usesExplicitDuration: true)
            }
            return ClassifiedLimit(window: key == "primary" ? .primary : .secondary, values: values, usesExplicitDuration: true)
        }

        let window: QuotaWindow.Kind = key == "primary" ? .primary : .secondary
        return ClassifiedLimit(window: window, values: values, usesExplicitDuration: false)
    }

    private func selectLimit(
        _ candidates: [ClassifiedLimit],
        window: QuotaWindow.Kind
    ) -> ClassifiedLimit? {
        candidates.first { $0.window == window && $0.usesExplicitDuration }
            ?? candidates.first { $0.window == window }
    }

    private func finiteUsedPercent(in values: [String: CodexJSONValue]) -> Double? {
        values["usedPercent"]?.numberValue.flatMap { $0.isFinite ? $0 : nil }
    }

    private func resetDate(in values: [String: CodexJSONValue]) -> Date? {
        values["resetsAt"]?.numberValue.map(Date.init(timeIntervalSince1970:))
    }

    /// 기존 단일 응답과 Codex 버킷의 구간·차단 상태 혼합 방지
    private func selectedCodexLimits(in result: [String: CodexJSONValue]) -> [String: CodexJSONValue]? {
        if let bucket = result["rateLimitsByLimitId"]?.objectValue?["codex"]?.objectValue {
            return bucket
        }
        guard let historical = result["rateLimits"]?.objectValue,
              historical["limitId"]?.stringValue.map({ $0 == "codex" }) ?? true else { return nil }
        return historical
    }

    private func map(_ error: CodexProcessError) -> CodexQuotaServiceError {
        switch error {
        case .timeout:
            return .timeout
        case .cancelled:
            return .cancelled
        case let .processExited(status):
            return .processCrashed(status)
        case let .launchFailed(message):
            return .transport(message)
        case .notRunning:
            return .processCrashed(nil)
        case let .writeFailed(message), let .readFailed(message):
            return .transport(message)
        }
    }
}

package final class CodexQuotaFetchCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var transport: (any CodexProcessTransport)?
    private var transportCancellationSent = false

    /// 잠금 안의 취소 상태 조회
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// 조회 transport를 등록하고 선행 취소를 한 번 전달
    func install(_ transport: any CodexProcessTransport) {
        lock.lock()
        self.transport = transport
        let shouldCancel = cancelled && !transportCancellationSent
        if shouldCancel { transportCancellationSent = true }
        lock.unlock()
        if shouldCancel { transport.cancel() }
    }

    /// 동기 read를 깨울 transport 취소를 중복 없이 전달
    func cancel() {
        lock.lock()
        cancelled = true
        let transport = self.transport
        let shouldCancel = transport != nil && !transportCancellationSent
        if shouldCancel { transportCancellationSent = true }
        lock.unlock()
        if shouldCancel { transport?.cancel() }
    }
}
