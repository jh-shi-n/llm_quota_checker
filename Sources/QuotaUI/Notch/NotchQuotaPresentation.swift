import Foundation
import QuotaFeatures
import QuotaCore
struct NotchQuotaPresentation {
    let fiveHour: Double?
    let overall: Double?
    /// 5시간 한도 미제공 시 전체 잔여량으로 보완하는 대표 숫자
    var numberPercent: Double? { fiveHour ?? overall }
    let placeholder: String
    let decimalPlaces: Int
    static let track = QuotaRGB(red: 0x3A, green: 0x3A, blue: 0x3A)
    static let secondary = QuotaRGB(red: 0x9A, green: 0x9A, blue: 0x9A)

    /// 기존 계정 상태 분류 재사용 및 인증 불가 상태의 이전 값 숨김
    // Keep the Swift 6.4 release optimizer from folding this into the SwiftUI builder.
    @inline(never) init(account: AccountSnapshot, decimalPlaces: Int = 0) {
        self.decimalPlaces = decimalPlaces
        let state = QuotaDonutState(account: account)
        switch account.status {
        case .normal, .offline, .loading, .timeout, .error:
            fiveHour = account.notchRemaining.short.map(QuotaColors.clampedPercent)
            overall = account.notchRemaining.weekly.map(QuotaColors.clampedPercent)
        case .notConfigured, .loginRequired, .codexNotFound:
            fiveHour = nil
            overall = nil
        }
        placeholder = state.centerSymbol ?? (state.isLoading ? "…" : "—")
    }

    /// 범위 정규화 후 기존 숫자 반올림 규칙 적용; 누락값 구분
    func text(_ value: Double?) -> String {
        value.map { QuotaDonutMetrics.compactValueText($0, decimalPlaces: decimalPlaces) } ?? placeholder
    }

    /// 반올림 이전 실제 잔여량 기준의 초록·노랑·빨강 선택
    static func color(for value: Double?) -> QuotaRGB {
        guard let value else { return secondary }
        switch QuotaColors.clampedPercent(value) {
        case 50...: return QuotaColors.normal
        case 20..<50: return QuotaColors.attention
        default: return QuotaColors.low
        }
    }

    /// 누락값과 비정상 수치를 포함하는 0…1 채움 비율
    static func progress(_ value: Double?) -> Double {
        value.map { QuotaColors.clampedPercent($0) / 100 } ?? 0
    }
}
