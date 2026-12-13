import QuotaCore
// 목적: 노치 디자인 종류·크기와 새 디자인의 순수 표시 계산 정의
// 이용처: 설정 미리보기·노치 그래픽·패널 배치
// 사용방법: 스타일 선택 및 계정별 NotchQuotaPresentation 생성
// 실행 예시: NotchQuotaPresentation(account: account)
import Foundation

/// 기존 링을 기본값으로 유지하는 노치 디자인
public enum NotchDisplayStyle: String, CaseIterable, Sendable {
    case ring, horizontalBars, verticalBars, stackedNumbers

    /// 설정에 표시할 디자인 이름
    public var title: String {
        switch self {
        case .ring: "링"
        case .horizontalBars: "숫자 + 가로막대"
        case .verticalBars: "숫자 + 세로막대"
        case .stackedNumbers: "숫자 2단"
        }
    }

    /// 비율 유지 축소의 기준이 되는 디자인별 원래 크기
    public var size: CGSize {
        switch self {
        case .ring: CGSize(width: 22, height: 22)
        case .horizontalBars: CGSize(width: 34, height: 30)
        case .verticalBars: CGSize(width: 22, height: 22)
        case .stackedNumbers: CGSize(width: 22, height: 22)
        }
    }

    /// Swift 6.4 릴리스 최적화 시 뷰 빌더와 크기 계산을 분리한다.
    @inline(never) public func scale(forDiameter diameter: CGFloat) -> CGFloat {
        fittedSize(forDiameter: diameter).width / size.width
    }

    public func fittedSize(forDiameter diameter: CGFloat) -> CGSize {
        let safeDiameter = diameter.isFinite ? max(0, diameter) : 0
        let scale = safeDiameter / max(size.width, size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}

/// 링과 독립된 5시간·전체 값 표시 및 새 디자인의 50·20 경계 규칙
