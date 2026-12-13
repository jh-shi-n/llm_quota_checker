import Foundation
public enum DiagnosticEvent: String, CaseIterable, Sendable {
    case appFailure
    case appStarted
    case appTerminating
    case appWoke
    case launchAtLoginStatusRead
    case launchAtLoginChanged
    case cliDetected
    case probeRequested
    case probeRejected
    case probeStarted
    case probeFinished
    case probeResultApplied
    case probeResultDiscarded
    case probeCancelled
    case catalogStarted
    case catalogFinished
    case processStarted
    case processFinished
    case quotaRefreshStarted
    case quotaRefreshFinished
    case claudeUsageQueryFinished
    case unknownPlan
    case quotaResultApplied
    case quotaResultDiscarded
    case accountReconfigured
    case resetCreditRequested
    case resetCreditRejected
    case resetCreditFinished
    case automaticResetPingDetected
    case automaticResetPingSkipped
    case automaticResetPingAttempt
    case automaticResetPingFinished
    case quotaResetDetected
    case quotaResetNotification
    case resetObservationUpdated
    case resetConfirmationUpdated
}

/// - 목적: OSLog·파일 진단 수준
public enum DiagnosticLevel: String, Sendable {
    case notice
    case error
    case debug
}

/// - 목적: 저장을 허용한 진단 필드 목록
public enum DiagnosticField: String, CaseIterable, Sendable {
    case appErrorCode
    case generation
    case durationMS
    case exitCode
    case failure
    case errorDomain
    case errorCode
    case status
    case model
    case version
    case build
    case cliVersion
    case provider
    case forceFresh
    case applied
    case primaryResetBefore
    case primaryResetAfter
    case secondaryResetBefore
    case secondaryResetAfter
    case inputTokens
    case outputTokens
    case requestID
    case reason
    case attempt
    case window
    case cause
    case observation
    case segmentID
}

/// - 목적: 진단 JSONL에 저장할 값 형식
public enum DiagnosticValue: Sendable {
    case integer(Int)
    case boolean(Bool)
    case timestamp(Date)
    case identifier(String)
}

public protocol DiagnosticSink: Sendable {
    func record(_ event: DiagnosticEvent, level: DiagnosticLevel, operationID: UUID?,
                accountID: String?, fields: [DiagnosticField: DiagnosticValue])
}
public extension DiagnosticSink {
    func record(_ event: DiagnosticEvent, level: DiagnosticLevel = .notice, operationID: UUID? = nil,
                accountID: String? = nil, fields: [DiagnosticField: DiagnosticValue] = [:]) {
        record(event, level: level, operationID: operationID, accountID: accountID, fields: fields)
    }
}
private struct SilentLog: DiagnosticSink {
    func record(_ event: DiagnosticEvent, level: DiagnosticLevel, operationID: UUID?,
                accountID: String?, fields: [DiagnosticField: DiagnosticValue]) {}
}
public final class DiagnosticDestination: @unchecked Sendable {
    private let lock = NSLock()
    private var target: any DiagnosticSink = SilentLog()
    public init() {}
    public var sink: any DiagnosticSink {
        get { lock.lock(); defer { lock.unlock() }; return target }
        set { lock.lock(); defer { lock.unlock() }; target = newValue }
    }
}
