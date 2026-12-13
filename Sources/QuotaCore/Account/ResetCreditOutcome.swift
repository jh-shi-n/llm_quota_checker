import Foundation
/// 서버의 리셋권 사용 결과 구분
public enum ResetCreditOutcome: String, Equatable, Sendable {
    case reset, nothingToReset, noCredit, alreadyRedeemed

    public var message: String {
        switch self {
        case .reset: return "리셋권을 사용했습니다."
        case .alreadyRedeemed: return "이미 처리된 사용 요청입니다."
        case .nothingToReset: return "현재 초기화할 수 있는 한도가 없습니다."
        case .noCredit: return "사용 가능한 리셋권이 없습니다."
        }
    }
}
