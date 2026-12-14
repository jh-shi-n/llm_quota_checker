import QuotaCore
import Foundation
public typealias UsageWindowProbeRunner = @MainActor @Sendable (AccountSnapshot) async -> UsageWindowProbePresentationResult
public typealias TokenUsageSnapshotLookup = @MainActor @Sendable (String) async -> TokenUsageSnapshot?
public typealias TokenUsageSnapshotRefresh = @MainActor @Sendable (AccountSnapshot) async -> TokenUsageSnapshot
public typealias TokenUsageCacheLookup = TokenUsageSnapshotLookup
public typealias TokenUsageRefreshHandler = TokenUsageSnapshotRefresh

/// - 목적: Ping 결과와 최신 한도 갱신 관찰값의 UI 전달
/// - 보관 정보: 제한된 결과, 두 Reset 구간, 성공한 갱신 계정 스냅샷
/// - 제외 정보: 프로세스 출력, 계정 경로
public struct UsageWindowProbePresentationResult: Equatable, Sendable {
    public let result: UsageWindowProbeResult
    public let primaryResetBefore: Date?
    public let primaryResetAfter: Date?
    public let secondaryResetBefore: Date?
    public let secondaryResetAfter: Date?
    public let quotaRefreshSucceeded: Bool?
    public let refreshedAccount: AccountSnapshot?
    /// 계정 경로와 세대가 현재 상세와 일치하는지 여부
    public let isCurrentAccount: Bool
    public let resetConfirmation: ResetTimeConfirmationResult?

    /// 하위 호환 가능한 Ping 및 한도 갱신 결과 생성
    public init(
        result: UsageWindowProbeResult,
        primaryResetBefore: Date? = nil,
        primaryResetAfter: Date? = nil,
        secondaryResetBefore: Date? = nil,
        secondaryResetAfter: Date? = nil,
        quotaRefreshSucceeded: Bool? = nil,
        refreshedAccount: AccountSnapshot? = nil,
        isCurrentAccount: Bool = true,
        resetConfirmation: ResetTimeConfirmationResult? = nil
    ) {
        self.result = result
        self.primaryResetBefore = primaryResetBefore
        self.primaryResetAfter = primaryResetAfter
        self.secondaryResetBefore = secondaryResetBefore
        self.secondaryResetAfter = secondaryResetAfter
        self.quotaRefreshSucceeded = quotaRefreshSucceeded
        self.refreshedAccount = refreshedAccount
        self.isCurrentAccount = isCurrentAccount
        self.resetConfirmation = resetConfirmation
    }

    public var isSuccess: Bool { result.isSuccess }
    public var usage: UsageWindowProbeTokenUsage? { result.usage }
    public var failureCategory: UsageWindowProbeFailureCategory? { result.failureCategory }
}

public typealias UsageWindowProbeCompositeResult = UsageWindowProbePresentationResult
public typealias UsageWindowProbeOutcome = UsageWindowProbePresentationResult

/// 계정 대시보드의 스냅샷 선택 정책
public enum AccountDashboardActionState {
    public static func canRunProbe(
        account: AccountSnapshot,
        isRunning: Bool
    ) -> Bool {
        account.status != .notConfigured && account.status != .offline && !isRunning
    }
}
