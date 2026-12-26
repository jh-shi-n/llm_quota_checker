import QuotaCore
import QuotaFeatures
import SwiftUI

/// The summary is read-only. Changing the automatic Ping policy stays in Settings.
public struct ConnectedServicesView: View {
    public let sections: [ServiceMenuSection]
    public let canAdd: Bool
    public let needsConfirmation: Bool
    public let onConnect: () -> Void
    public let onSettings: () -> Void

    public init(sections: [ServiceMenuSection], canAdd: Bool, needsConfirmation: Bool = false,
                onConnect: @escaping () -> Void, onSettings: @escaping () -> Void) {
        self.sections = sections
        self.canAdd = canAdd
        self.needsConfirmation = needsConfirmation
        self.onConnect = onConnect
        self.onSettings = onSettings
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("LLM Quota Checker").font(.headline)
            ForEach(sections) { section in
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    ServiceBadge(provider: section.id)
                    ForEach(section.accounts) { account in
                        HStack {
                            Text(account.verified ? "연결 계정" : "등록 계정").foregroundStyle(.secondary).fixedSize()
                            Spacer()
                            Text(account.displayName).lineLimit(1).truncationMode(.middle)
                            Text("*****").foregroundStyle(.secondary).fixedSize()
                                .accessibilityLabel("계정 정보 숨김")
                        }
                        if let activity = account.activity {
                            Label(section.accounts.count == 1 ? activity : "\(account.displayName) · \(activity)", systemImage: "waveform")
                                .foregroundStyle(.secondary).font(.caption)
                                .padding(.leading, section.accounts.count == 1 ? 0 : 12)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack {
                        Text(SettingsView.automaticPingLabel).foregroundStyle(.secondary)
                        Spacer()
                        Text(section.pingText)
                            .foregroundStyle(section.enabled == nil ? Color.secondary : Color.primary)
                    }
                }
                .font(.callout)
            }
            Divider()
            if needsConfirmation {
                Button(action: onSettings) {
                    Label("이전 폴더의 서비스 확인 · 계정 설정 열기", systemImage: "folder.badge.questionmark")
                        .font(.caption)
                }
                .buttonStyle(.link)
            }
            if !canAdd {
                Text("슬롯 \(SlotLayout.capacity)개를 모두 사용 중입니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("설정 열기", action: onSettings)
                    .buttonStyle(.appAction)
                Button("계정 연결", action: onConnect)
                    .buttonStyle(.appPrimary)
                    .disabled(!canAdd)
                    .help(canAdd ? "추가할 계정을 선택합니다." : "계정 설정에서 슬롯을 비우면 추가할 수 있습니다.")
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}
