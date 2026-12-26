import QuotaCore
import QuotaFeatures
// 목적: 서버 계정 토큰 그래프의 형태·날짜 표시 범위 설정
// 이용처: 앱 설정의 토큰 사용량 섹션
// 사용방법: 저장된 표시 옵션 바인딩 전달
import SwiftUI

/// 서버 보관 범위와 구분한 그래프 표시 정책
struct TokenUsageSettingsSection: View {
    @Binding var options: TokenUsageOptions

    var body: some View {
        Section("계정 토큰 사용량") {
            Picker("표시 방식", selection: $options.displayMode) {
                ForEach(TokenUsageDisplayMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("token-usage-display-mode")
            Picker("날짜 표시 범위", selection: $options.displayRangeMonths) {
                Text("3개월").tag(3)
                Text("6개월").tag(6)
                Text("1년").tag(12)
            }
            Text("서버 사용량을 우선 표시합니다.\n오늘 값이 없을 때만 이 Mac의 기록을 사용합니다.\n잔디 차트에는 최근 24주가 표시됩니다.")
                .font(.caption).foregroundStyle(.secondary)
            Text("날짜 기준은 UTC입니다.\n기록이 없는 날은 사용량이 0인 날과 구분합니다.\n로컬 기록은 서버의 누적값과 일 최대값에 포함하지 않습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
