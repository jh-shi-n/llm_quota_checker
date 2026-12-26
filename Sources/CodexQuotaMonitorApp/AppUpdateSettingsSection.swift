import QuotaCore
import QuotaInfrastructure
import QuotaUI
// 목적: 설치 버전·최신 릴리스 확인과 사용자 선택에 따른 업데이트 설치
// 이용처: 앱 설정의 업데이트 영역
// 사용방법: 앱이 소유한 AppUpdateStore 전달
import SwiftUI

/// 자동 설치 없이 사용자가 선택한 새 버전만 다운로드·설치
public struct AppUpdateSettingsSection: View {
    @ObservedObject private var store: AppUpdateStore

    /// 설정 창 재진입에도 공유되는 업데이트 상태 연결
    public init(store: AppUpdateStore) { self.store = store }

    public var body: some View {
        Section("앱 업데이트") {
            LabeledContent("현재 버전", value: store.currentVersionDisplay)
            if let latest = store.latest {
                LabeledContent("최근 확인한 버전", value: latest.displayVersion)
            }
            HStack {
                Text(store.statusText)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if store.isChecking || store.isInstalling { ProgressView().controlSize(.small) }
                if store.updateAvailable {
                    Button("업데이트 설치 후 재실행") { store.install() }
                        .buttonStyle(.appPrimary)
                        .disabled(store.isChecking || store.isInstalling || !store.isOnline)
                } else {
                    checkButton
                }
            }
            if store.hasNewerRelease, store.isOnline, !store.checkFailed, let latest = store.latest {
                HStack {
                    if store.updateAvailable { checkButton }
                    Link("릴리스 내용 보기", destination: latest.pageURL)
                }
            }
            if let error = store.installationError {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            Text("앱 실행 중 하루에 한 번 새 버전을 확인합니다.\n‘업데이트 설치 후 재실행’을 누르면 설치 후 앱이 다시 열립니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var checkButton: some View {
        Button("업데이트 확인") { store.check() }
            .disabled(!store.isOnline || store.isChecking || store.isInstalling)
    }
}
