import QuotaCore
import QuotaFeatures
import SwiftUI

/// First launch introduces the app. Menu bar and Settings start with account selection.
public struct AccountSetupView: View {
    public static let windowSize = CGSize(width: 620, height: 580)
    @ObservedObject private var guide: AccountConnectionGuide
    private let onClose: () -> Void

    public init(guide: AccountConnectionGuide, onClose: @escaping () -> Void) {
        self.guide = guide
        self.onClose = onClose
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if guide.page == .introduction {
                introduction
            } else {
                accountList
            }
            Divider()
            footer
        }
        .padding(24)
        .frame(minWidth: Self.windowSize.width, maxWidth: .infinity, minHeight: Self.windowSize.height,
               maxHeight: .infinity, alignment: .topLeading)
        .preferredColorScheme(.dark)
        .buttonStyle(.appAction)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("LLM Quota Checker", systemImage: "chart.pie.fill")
                .font(.headline).foregroundStyle(.secondary)
            Text(guide.isRecovery ? "계정을 다시 연결해 주세요" : "상단바에서 사용량을 확인하세요")
                .font(.title.weight(.semibold))
            Text(guide.isRecovery ? "기존 계정 폴더를 찾지 못했습니다.\n사용할 계정을 다시 선택하세요."
                 : "계정을 최대 4개까지 연결할 수 있습니다.\n한도와 사용 기록을 한곳에서 확인하세요.")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 14) {
                feature("계정별 남은 한도와 초기화 시각을 확인합니다.", systemImage: "gauge.with.dots.needle.50percent")
                feature("지원하는 서비스의 일별 토큰 사용량을 비교합니다.", systemImage: "chart.bar")
                feature("초기화 알림과 새 버전 안내를 받을 수 있습니다.", systemImage: "bell")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            Text("연결 가능한 서비스").font(.headline)
            VStack(spacing: 12) {
                service("Codex", "Codex CLI의 계정 폴더", "https://developers.openai.com/codex/cli")
                service("Claude", "Claude Code의 계정 폴더", "https://code.claude.com/docs/en/quickstart")
                service("Antigravity (Gemini)", "현재 로그인한 계정 1개",
                        "https://antigravity.google/docs/getting-started/?app=antigravity&tab=cli")
            }
            Text("먼저 사용할 CLI에 로그인하세요.\n다음 화면에서 선택한 계정만 확인하고 등록합니다.")
                .font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }

    private func feature(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage).frame(width: 20).accessibilityHidden(true)
            Text(title)
        }
    }

    private func service(_ title: String, _ detail: String, _ address: String) -> some View {
        HStack(spacing: 12) {
            Text(title).fontWeight(.medium).frame(width: 145, alignment: .leading)
            Text(detail).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let url = URL(string: address) {
                Link("설치 안내 ↗", destination: url).buttonStyle(.link).accessibilityLabel("\(title) 설치 안내")
            }
        }
    }

    private var accountList: some View {
        let finished = guide.page == .complete
        let connected = guide.connectedCount
        let failed = guide.busy ? 0 : guide.failedCount
        let saved = guide.savedCount - connected
        let folderLabel = saved > 0 ? " · 폴더만 저장 \(saved)개" : ""
        let selectionTitle = failed > 0 ? "연결 완료 \(connected)개\(folderLabel) · 실패 \(failed)개" : "다음 서비스 중 어떤 계정의 한도를 확인할까요?"
        return VStack(alignment: .leading, spacing: 12) {
            Text(finished ? (connected == 0 ? "계정 폴더를 저장했습니다" : "계정 연결 완료") : selectionTitle)
                .font(.title2.weight(.semibold))
            if finished {
                let folders = guide.savedCount - connected
                Text(folders == 0 ? "\(connected)개 계정을 연결했습니다." :
                     connected == 0 ? "폴더 \(folders)개를 저장했습니다.\n다음 새로고침에서 한도를 확인합니다." :
                     "연결 완료 \(connected)개 · 폴더만 저장 \(folders)개")
                    .foregroundStyle(.secondary)
            } else if failed > 0 {
                Text(guide.canEnter ? "실패한 계정만 다시 연결할 수 있습니다.\n저장한 계정으로 먼저 시작해도 됩니다."
                                    : "실패한 계정의 폴더와 로그인 상태를 확인하세요.\n해당 계정에서 ‘다시 연결’을 누르세요.")
                    .foregroundStyle(.secondary)
            } else {
                Text("계정을 한 개 이상 선택하세요.\n위에서부터 차례로 확인한 뒤 성공한 계정만 연결합니다.")
                    .foregroundStyle(.secondary)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(guide.results) { row in
                            candidate(row).id(row.id)
                        }
                        if !finished {
                            HStack {
                                Menu("계정 폴더 추가") {
                                    ForEach(ProviderRegistry.providers.filter { !$0.capabilities.usesCurrentLogin }, id: \.id) { provider in
                                        Button(provider.displayName) { guide.addFolder(for: provider) }
                                    }
                                }
                                .fixedSize()
                                .disabled(guide.busy || !guide.canAddFolder || guide.remaining == 0)
                                Spacer()
                                Text("계정은 최대 \(SlotLayout.capacity)개까지 연결할 수 있습니다.")
                                    .foregroundStyle(.secondary).font(.caption)
                            }
                            DisclosureGroup("계정 폴더 경로 확인 방법") { AccountPathHelpView() }.font(.callout)
                        }
                    }
                    .padding(2)
                }
                .onChange(of: guide.candidates.first { $0.status == .checking }?.id) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: guide.isChecking) { _, checking in
                    if !checking, let failed = guide.candidates.first(where: { $0.status == .failed }) {
                        proxy.scrollTo(failed.id, anchor: .top)
                    }
                }
            }
            if let message = guide.message {
                Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if guide.remaining == 0 && !finished {
                Text("빈 슬롯이 없습니다.\n설정 → 계정에서 기존 연결을 확인하세요.").foregroundStyle(.orange)
            }
            Text(guide.savedCount > 0 ? "연결한 계정은 설정 → 계정에서 관리할 수 있습니다."
                 : "창을 닫았다면 상단바 아이콘에서 ‘계정 연결’을 누르세요.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func candidate(_ row: AccountConnectionGuide.Candidate) -> some View {
        let currentLogin = row.provider.capabilities.usesCurrentLogin
        let name = currentLogin ? "Antigravity (Gemini)" : row.provider.displayName
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                if row.locked {
                    Image(systemName: row.status == .connected ? "checkmark.circle.fill" : "folder")
                        .foregroundStyle(row.status == .connected ? Color.green : .secondary)
                    Text(name)
                    if let slot = row.slot {
                        Text(SettingsAccountLabel.slot(slot)).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Toggle(name, isOn: Binding(get: { row.selected }, set: { guide.toggle(row.id, selected: $0) }))
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("setup-select-\(row.provider.rawValue)-\(row.id)")
                        .disabled(guide.busy || (!row.selected && guide.selectedCount >= guide.remaining))
                }
                Spacer()
                status(row)
            }
            .font(.callout.weight(.semibold))
            if row.locked {
                Text(row.account?.email ?? (currentLogin ? "현재 agy 로그인" : row.path))
                    .lineLimit(1).truncationMode(.middle).help(row.path).textSelection(.enabled)
                if let account = row.account, let summary = Self.quotaSummary(account) {
                    Text(summary).monospacedDigit().font(.callout)
                }
                if row.status == .savedFolder {
                    Text("조회하지 못한 한도는 다음 새로고침에서 확인합니다.").font(.caption)
                }
            } else {
                HStack {
                    TextField("계정 폴더 경로", text: Binding(get: { row.path }, set: { guide.changePath(row.id, to: $0) }))
                        .labelsHidden().textFieldStyle(.roundedBorder).help(row.path)
                        .font(.system(.callout, design: .monospaced))
                        .accessibilityLabel("\(name) 계정 폴더 경로")
                    Button("폴더 선택") {
                        if let selected = AccountFolderPicker.choose(currentPath: row.path) {
                            guide.changePath(row.id, to: selected)
                        }
                    }
                }
                .disabled(guide.busy)
                if currentLogin {
                    Text("현재 agy에 로그인한 계정 1개만 연결할 수 있습니다.\n폴더를 바꿔도 로그인 계정은 바뀌지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let detail = row.detail {
                Text(detail).font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack {
                    Button("다시 연결") { guide.connect(only: row.id) }
                    if row.canSaveFolder { Button("폴더만 저장") { guide.saveFolder(row.id) } }
                }
                .disabled(guide.busy || guide.remaining == 0)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func status(_ row: AccountConnectionGuide.Candidate) -> some View {
        switch row.status {
        case .ready: EmptyView()
        case .existing: Text("이미 연결됨").foregroundStyle(.secondary)
        case .checking:
            ProgressView().controlSize(.small)
            Text("계정 확인 중")
        case .failed: Label("연결 실패", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .connected: Text("연결 완료").foregroundStyle(.green)
        case .savedFolder: Text("폴더 저장 완료").foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            if guide.page != .complete {
                Button(guide.savedCount > 0 ? "닫기" : "나중에", action: close)
                    .keyboardShortcut(.cancelAction)
                if guide.page == .accounts && !guide.busy {
                    Button("이전") { guide.showIntroduction() }
                }
            }
            Spacer()
            switch guide.page {
            case .introduction:
                Button("계정 선택하기") { guide.showAccounts() }.buttonStyle(.appPrimary)
                    .keyboardShortcut(.defaultAction)
            case .accounts:
                if guide.busy {
                    Button("확인 중단") { guide.stop() }
                } else {
                    if guide.canEnter {
                        let count = guide.connectedCount
                        Button(count == guide.savedCount ? "연결한 \(count)개로 시작하기" : "저장한 계정으로 시작하기",
                               action: close)
                            .buttonStyle(.appPrimary)
                    } else if !guide.shouldOnlyRetry {
                        Text("\(guide.selectedCount)개 선택 · 연결 후 남는 자리 \(max(0, guide.remaining - guide.selectedCount))개").font(.caption).foregroundStyle(.secondary)
                        Button("선택한 계정 연결") { guide.connect() }
                            .buttonStyle(.appPrimary).disabled(!guide.canStart)
                    }
                }
            case .complete:
                if guide.remaining > 0 { Button("계정 더 연결") { guide.showAccounts() } }
                Button("시작하기", action: close).buttonStyle(.appPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func close() {
        guide.close()
        onClose()
    }

    static func quotaSummary(_ account: AccountSnapshot) -> String? {
        switch account.quotaReport {
        case .unlimited: return "고정 한도 없음 · 크레딧 차감"
        case .unavailable: return nil
        case .windows(let windows):
            let reported = windows.compactMap { window -> String? in
                guard let remaining = window.remaining else { return nil }
                let title = window.kind == .model ? AccountQuotaSection.modelTitle(window.id)
                    : AccountDashboardFormatting.quotaWindowTitle(minutes: window.minutes, primary: window.kind == .primary)
                return "\(title) \(QuotaDonutView.percentText(remaining, decimalPlaces: 0)) 남음"
            }
            return reported.isEmpty ? nil : reported.joined(separator: "  ·  ")
        }
    }
}
