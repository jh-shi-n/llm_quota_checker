import SwiftUI
import QuotaCore
import QuotaFeatures

/// Each service owns its own task, loading state and retry.
struct PingModelSettings: View {
    let service: ProviderID
    @ObservedObject var preferences: PreferencesStore
    let active: Bool
    let load: PingCatalogLoader
    @State private var models = [String]()
    @State private var refresh = 0
    @State private var completedRefresh = 0
    @State private var busy = false
    @State private var failed = false

    private struct Key: Equatable {
        let active: Bool
        let connections: [UUID]
        let refresh: Int
    }

    private var key: Key {
        let ids = preferences.slots.compactMap { slot -> UUID? in
            guard let item = slot.connection, item.provider == service else { return nil }
            return item.id
        }
        return Key(active: active, connections: ids, refresh: refresh)
    }

    private var automaticTitle: String {
        if let alias = service.capabilities.pingModelAliases.first { return "자동 · " + alias.capitalized }
        return service.capabilities.usesCurrentLogin ? "자동 · 경량 모델" : "자동 · 최신 Luna"
    }

    var body: some View {
        let current = preferences.pingModel(for: service)
        let selection = current.identifier
        let automatic = PingModelSelection.automatic.identifier
        let aliases = service.capabilities.pingModelAliases
        let choices = aliases.isEmpty ? models : aliases
        let missing = selection != automatic && !choices.contains(selection)
        let request = key
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                ServiceBadge(provider: service)
                Spacer()
                Toggle(SettingsView.automaticPingLabel, isOn: Binding(
                    get: { preferences.automaticPingEnabled(for: service) },
                    set: { preferences.updateAutomaticResetPing($0, for: service) }
                )).toggleStyle(.switch).controlSize(.small)
            }
            HStack {
                Picker("모델", selection: Binding(get: { selection }, set: { slug in
                    guard slug == automatic || choices.contains(slug) else { return }
                    preferences.updatePingModel(.init(identifier: slug), for: service)
                })) {
                    Text(automaticTitle).tag(automatic)
                    if missing { Text(selection).tag(selection) }
                    ForEach(choices, id: \.self) { slug in
                        Text(aliases.isEmpty ? slug : slug.capitalized).tag(slug)
                    }
                }
                .lineLimit(1)
                if aliases.isEmpty {
                    if busy { ProgressView().controlSize(.small) }
                    Button { refresh += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(busy).help("모델 목록 새로고침")
                        .accessibilityLabel("\(service.displayName) 모델 목록 새로고침")
                }
            }
            if failed {
                Text(models.isEmpty ? "모델 목록을 불러오지 못했습니다.\nCLI 설치와 로그인 상태를 확인하세요."
                                   : "이전 목록입니다.\n새로고침해서 다시 확인하세요.")
                    .foregroundStyle(.orange).font(.caption)
            } else if missing && !busy {
                Text("현재 목록에 없는 모델입니다.\n다른 모델로 대신 보내지 않습니다.").foregroundStyle(.orange).font(.caption)
            }
            Text(service.capabilities.usesCurrentLogin
                ? "현재 로그인한 계정에 적용합니다.\nCLI에 요청 기록이 남습니다."
                : "연결한 모든 \(service.displayName) 계정에 적용합니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .task(id: request) {
            guard request.active, aliases.isEmpty else { return }
            busy = true
            failed = false
            let cached = await load(service, request.connections, .cached)
            guard !Task.isCancelled else { return }
            models = cached.models
            if cached.stale || request.refresh != completedRefresh {
                let result = await load(service, request.connections, .refresh)
                guard !Task.isCancelled else { return }
                models = result.models
                failed = result.stale
                completedRefresh = request.refresh
            }
            busy = false
        }
    }
}
