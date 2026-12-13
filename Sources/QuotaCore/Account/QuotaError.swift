import Foundation

public enum CodexQuotaServiceError: Error, Equatable, Sendable {
    case notConfigured
    case accountChanged
    case loginRequired
    case codexNotFound
    case timeout
    case cancelled
    case processCrashed(Int32?)
    case malformedResponse(String)
    case protocolError(String)
    case transport(String)
}

extension CodexQuotaServiceError: LocalizedError {
    public var errorDescription: String? {
        appErrorCode.message(failureSummary)
    }

    /// 외부 응답·프로토콜 원문 대신 고정된 사용자 안내 반환
    private var failureSummary: String {
        switch self {
        case .notConfigured:
            return "Codex - Account Not Configured"
        case .accountChanged:
            return "로그인 계정이 변경되었습니다. 새로고침 후 다시 시도해 주세요."
        case .loginRequired:
            return "Codex - Login Required"
        case .codexNotFound:
            return "Codex - Codex cli not found"
        case .timeout:
            return "Codex - app-server timed out"
        case .cancelled:
            return "Codex - app-server request was cancelled"
        case let .processCrashed(status):
            if let status { return "Codex - app-server exited with status \(status)" }
            return "Codex - app-server exited unexpectedly"
        case .malformedResponse:
            return "Codex - Internal Error"
        case .protocolError:
            return "Codex 요청 처리에 실패했습니다."
        case .transport:
            return "Codex 연결에 실패했습니다."
        }
    }
}
