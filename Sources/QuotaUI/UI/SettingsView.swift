import QuotaCore
import QuotaFeatures
// 목적: 설정 창 라우팅과 계정 표시·앱 설정 편집 UI 제공
import SwiftUI

public enum SettingsWindowPresentationRoute: Equatable, Sendable {
    case focusSettingsScene
    case createFallback
    case focusExistingFallback
}

/// Pure routing policy used by the app delegate. A handled Settings action
/// keeps the SwiftUI scene as the host; an unhandled action gets one reusable
/// fallback host, which always wins once it exists.
public enum SettingsWindowPresentationPolicy {
    public static func route(
        actionHandled: Bool,
        hasFallbackWindow: Bool
    ) -> SettingsWindowPresentationRoute {
        if hasFallbackWindow {
            return .focusExistingFallback
        }
        return actionHandled ? .focusSettingsScene : .createFallback
    }
}

/// 목적: 호출자 바인딩을 통해 계정 표시와 앱 설정을 편집하는 화면
public struct SettingsView: View {
    public static let footerText = "OpenAI, Anthropic 및 Google과 제휴 관계가 없는 비공식 독립 프로젝트입니다."
    public static let automaticPingLabel = "초기화 후 자동 Ping"
    public static let refreshSectionTitle = "새로고침"
    public static let activitySectionTitle = "활동 알림"
    public static let quotaResetNotificationSectionTitle = "할당량 초기화 알림"
    public static let notificationPermissionSectionTitle = "알림 권한 및 테스트"
    public static let notificationPermissionHelp = "알림을 받으려면 ‘권한 요청’을 누르세요.\n사전 알림을 처음 켤 때도 권한을 요청합니다."
    public static let accountVisibilitySectionTitle = "표시할 계정"
    public static let accountDisplayOrderSectionTitle = "계정 표시 순서"
    public static let activityNotificationDurationLabel = "활동 알림 표시 시간"
    public static let launchAtLoginLabel = "로그인 시 자동 실행"
    /// 설정 창의 기본 콘텐츠 크기와 최소 콘텐츠 크기
    public static let defaultWindowSize = CGSize(width: 560, height: 720)
    public static let minimumWindowSize = CGSize(width: 480, height: 520)
    public static let refreshIntervalOptions: [Int] = [1, 5, 10, 30]
    public static let minimumRefreshIntervalMinutes = RefreshService.minimumIntervalMinutes
    public static let maximumRefreshIntervalMinutes = RefreshService.maximumIntervalMinutes
    nonisolated public static let accountPathCount = 4
    public static let accountPathSectionTitle = "계정 경로"
    public static let minimumActivityNotificationDurationSeconds = PreferencesStore.minimumActivityNotificationDurationSeconds
    public static let maximumActivityNotificationDurationSeconds = PreferencesStore.maximumActivityNotificationDurationSeconds

    /// Draft text used by the direct minute editor. Empty/non-numeric text is
    /// not committed, while numeric values use the shared service policy.
    public struct RefreshIntervalDraft: Equatable, Sendable {
        public private(set) var text: String

        public init(value: Int) {
            self.text = String(RefreshService.normalizedIntervalMinutes(value))
        }

        public mutating func replace(text: String) {
            self.text = text
        }

        @discardableResult
        public mutating func commit() -> Int? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let value = Int(trimmed) else { return nil }
            let normalized = RefreshService.normalizedIntervalMinutes(value)
            text = String(normalized)
            return normalized
        }
    }

    /// 적용 전까지 계정 설정과 캐시를 변경하지 않는 경로 초안
    public struct AccountPathsDraft {
        public private(set) var paths: [String]
        private var originalPaths: [String]
        public private(set) var conflicts = Set<Int>()
        public var edited: Bool { paths != originalPaths }

        public func canClean(at index: Int, saved: String) -> Bool {
            paths.indices.contains(index) && !conflicts.contains(index) && paths[index] == saved && originalPaths[index] == saved
        }
        public private(set) var validationErrors: [Int: AccountPathValidation] = [:]

        /// 현재 설정의 네 계정 경로 복사
        public init(paths: [String]) {
            let prefix = Array(paths.prefix(SettingsView.accountPathCount))
            self.paths = prefix + Array(repeating: "", count: max(0, SettingsView.accountPathCount - prefix.count))
            self.originalPaths = self.paths
        }

        /// 저장된 설정에 영향을 주지 않는 입력 교체
        public mutating func replace(at index: Int, text: String) {
            guard paths.indices.contains(index) else { return }
            paths[index] = text
            validationErrors[index] = nil
            if text == originalPaths[index] { conflicts.remove(index) }
        }

        /// 외부 경로 변경 시 미편집 슬롯만 갱신하고 현재 저장 기준 갱신
        public mutating func synchronize(paths savedPaths: [String]) {
            let current = SettingsView.paddedAccountPaths(savedPaths)
            for index in paths.indices where current[index] != originalPaths[index] {
                if paths[index] == originalPaths[index] || paths[index] == current[index] {
                    paths[index] = current[index]
                    conflicts.remove(index)
                } else {
                    conflicts.insert(index)
                }
                validationErrors[index] = nil
            }
            originalPaths = current
        }

        public mutating func resolve(_ index: Int, keepDraft: Bool) {
            guard conflicts.remove(index) != nil else { return }
            if !keepDraft { paths[index] = originalPaths[index] }
            validationErrors[index] = nil
        }

        /// 모든 경로의 검증 성공 시에만 정규화한 일괄 적용값 반환
        public mutating func commit(validator: AccountPathValidator) -> [String]? {
            guard conflicts.isEmpty else { return nil }
            validationErrors = [:]
            let normalized = paths.map(validator.normalizedPath)
            for (index, path) in normalized.enumerated() {
                guard path != validator.normalizedPath(originalPaths[index]) else { continue }
                let validation = validator.validate(path)
                if !validation.isAcceptable { validationErrors[index] = validation }
            }
            guard validationErrors.isEmpty else { return nil }
            paths = normalized
            return normalized
        }
    }

    @Binding public var tokenUsageOptions: TokenUsageOptions
    @Binding public var refreshIntervalMinutes: Int
    @Binding public var automaticRefreshEnabled: Bool
    @Binding public var resetReminderMinutes: Int
    @Binding public var accountPaths: [String]
    @Binding public var accountDisplayNames: [String: String]
    @Binding public var launchAtLogin: Bool
    private let launchAtLoginService: LaunchAtLoginService?
    @Binding public var notchDisplayStyle: NotchDisplayStyle
    @Binding public var showAccountLabels: Bool
    @Binding public var activityNotificationDurationSeconds: Int
    /// 화면에 표시할 활성 계정 ID 목록
    @Binding public var enabledAccountIDs: [String]
    /// 모든 계정의 표시 순서 목록
    @Binding public var accountDisplayOrder: [String]
    @ObservedObject public var notificationDelivery: QuotaResetNotificationDelivery
    @State private var accountNamesDraft: [String: String]
    @State private var refreshIntervalDraft: RefreshIntervalDraft
    @State private var accountPathsDraft: AccountPathsDraft
    /// 활성 계정 바인딩의 반응형 화면 초안
    @State private var enabledAccountDraft: [String]
    /// 표시 순서 바인딩의 반응형 화면 초안
    @State private var accountDisplayOrderDraft: [String]
    @StateObject private var navigation: SettingsNavigation
    private let accountPathValidator: AccountPathValidator
    private let onRetryNotificationAuthorization: () -> Void
    private let onSendNotificationTest: () -> Void
    private let onOpenNotificationSettings: () -> Void
    private let onConnectAccount: () -> Void
    private var onConfirmLegacy: (Int) -> Void = { _ in }
    private var connectionPreferences: PreferencesStore?
    private var loadModelSlugs: @Sendable () async -> [String] = { [] }
    @State private var legacyHomes = Set<URL>()
    @State private var cleanupRevision = 0
    private struct LegacyScan: Equatable { let folders: [URL]; let revision: Int }
    @State private var modelDraft = ""
    @State private var modelSlugs = [String]()
    private let appUpdateStore: AnyView?
    private let canClean: @Sendable (URL) -> Bool
    private let clean: @MainActor (URL) -> Void

    /// 목적: 배열형 경로와 설정 바인딩을 사용하는 화면 초기화
    /// 호환성: 새 계정 표시 바인딩은 기본값 제공
    @MainActor
    public init(
        connectionPreferences: PreferencesStore? = nil,
        onConfirmLegacy: @escaping (Int) -> Void = { _ in },
        loadModelSlugs: @escaping @Sendable () async -> [String] = { [] },
        refreshIntervalMinutes: Binding<Int>,
        accountPaths: Binding<[String]>,
        launchAtLogin: Binding<Bool>,
        launchAtLoginService: LaunchAtLoginService? = nil,
        notchDisplayStyle: Binding<NotchDisplayStyle> = .constant(.ring),
        showAccountLabels: Binding<Bool> = .constant(false),
        activityNotificationDurationSeconds: Binding<Int> = .constant(
            PreferencesStore.defaultActivityNotificationDurationSeconds
        ),
        accountPathValidator: AccountPathValidator = .live,
        enabledAccountIDs: Binding<[String]> = .constant(PreferencesStore.defaultEnabledAccountIDs),
        accountDisplayOrder: Binding<[String]> = .constant(PreferencesStore.defaultAccountDisplayOrder),
        accountDisplayNames: Binding<[String: String]> = .constant([:]),
        automaticRefreshEnabled: Binding<Bool> = .constant(true),
        resetReminderMinutes: Binding<Int> = .constant(5),
        notificationDelivery: QuotaResetNotificationDelivery = .unavailable,
        onRetryNotificationAuthorization: @escaping () -> Void = {},
        onSendNotificationTest: @escaping () -> Void = {},
        onOpenNotificationSettings: @escaping () -> Void = {},
        tokenUsageOptions: Binding<TokenUsageOptions> = .constant(TokenUsageOptions()),
        onConnectAccount: @escaping () -> Void = {},
        appUpdateStore: AnyView? = nil,
        navigation: SettingsNavigation = SettingsNavigation(),
        canClean: @escaping @Sendable (URL) -> Bool = { _ in false },
        clean: @escaping @MainActor (URL) -> Void = { _ in }
    ) {
        self._navigation = StateObject(wrappedValue: navigation)
        self.appUpdateStore = appUpdateStore
        self.canClean = canClean
        self.clean = clean
        self._tokenUsageOptions = tokenUsageOptions
        self._refreshIntervalMinutes = refreshIntervalMinutes
        self._automaticRefreshEnabled = automaticRefreshEnabled
        self._resetReminderMinutes = resetReminderMinutes
        self.connectionPreferences = connectionPreferences
        self.onConfirmLegacy = onConfirmLegacy
        self.loadModelSlugs = loadModelSlugs
        self._accountPaths = accountPaths
        self._launchAtLogin = launchAtLogin
        self.launchAtLoginService = launchAtLoginService
        self._notchDisplayStyle = notchDisplayStyle
        self._showAccountLabels = showAccountLabels
        self._activityNotificationDurationSeconds = activityNotificationDurationSeconds
        self._enabledAccountIDs = enabledAccountIDs
        self._accountDisplayOrder = accountDisplayOrder
        self._accountDisplayNames = accountDisplayNames
        self._accountNamesDraft = State(initialValue: accountDisplayNames.wrappedValue)
        self._notificationDelivery = ObservedObject(wrappedValue: notificationDelivery)
        self.onRetryNotificationAuthorization = onRetryNotificationAuthorization
        self.onSendNotificationTest = onSendNotificationTest
        self.onOpenNotificationSettings = onOpenNotificationSettings
        self.onConnectAccount = onConnectAccount
        self._refreshIntervalDraft = State(initialValue: RefreshIntervalDraft(value: refreshIntervalMinutes.wrappedValue))
        self._accountPathsDraft = State(initialValue: AccountPathsDraft(paths: accountPaths.wrappedValue))
        self._enabledAccountDraft = State(
            initialValue: Self.normalizedEnabledAccountIDs(enabledAccountIDs.wrappedValue)
        )
        self._accountDisplayOrderDraft = State(
            initialValue: Self.normalizedDisplayOrder(accountDisplayOrder.wrappedValue)
        )
        self.accountPathValidator = accountPathValidator
    }

    /// 목적: 개별 경로 바인딩을 유지하는 호스트용 화면 초기화
    /// 호환성: 새 계정 표시 바인딩은 기본값 제공
    @MainActor
    public init(
        refreshIntervalMinutes: Binding<Int>,
        account1Path: Binding<String>,
        account2Path: Binding<String>,
        account3Path: Binding<String>,
        account4Path: Binding<String>,
        launchAtLogin: Binding<Bool>,
        launchAtLoginService: LaunchAtLoginService? = nil,
        notchDisplayStyle: Binding<NotchDisplayStyle> = .constant(.ring),
        showAccountLabels: Binding<Bool> = .constant(false),
        activityNotificationDurationSeconds: Binding<Int> = .constant(
            PreferencesStore.defaultActivityNotificationDurationSeconds
        ),
        accountPathValidator: AccountPathValidator = .live,
        enabledAccountIDs: Binding<[String]> = .constant(PreferencesStore.defaultEnabledAccountIDs),
        accountDisplayOrder: Binding<[String]> = .constant(PreferencesStore.defaultAccountDisplayOrder),
        accountDisplayNames: Binding<[String: String]> = .constant([:]),
        automaticRefreshEnabled: Binding<Bool> = .constant(true),
        resetReminderMinutes: Binding<Int> = .constant(5),
        notificationDelivery: QuotaResetNotificationDelivery = .unavailable,
        onRetryNotificationAuthorization: @escaping () -> Void = {},
        onSendNotificationTest: @escaping () -> Void = {},
        onOpenNotificationSettings: @escaping () -> Void = {},
        tokenUsageOptions: Binding<TokenUsageOptions> = .constant(TokenUsageOptions()),
        onConnectAccount: @escaping () -> Void = {},
        appUpdateStore: AnyView? = nil,
        navigation: SettingsNavigation = SettingsNavigation(),
        canClean: @escaping @Sendable (URL) -> Bool = { _ in false },
        clean: @escaping @MainActor (URL) -> Void = { _ in }
    ) {
        self._navigation = StateObject(wrappedValue: navigation)
        self.appUpdateStore = appUpdateStore
        self.canClean = canClean
        self.clean = clean
        self._tokenUsageOptions = tokenUsageOptions
        self._refreshIntervalMinutes = refreshIntervalMinutes
        self._automaticRefreshEnabled = automaticRefreshEnabled
        self._resetReminderMinutes = resetReminderMinutes
        self._accountPaths = Binding(
            get: {
                [account1Path.wrappedValue, account2Path.wrappedValue, account3Path.wrappedValue, account4Path.wrappedValue]
            },
            set: { values in
                let normalized = values + Array(repeating: "", count: max(0, Self.accountPathCount - values.count))
                account1Path.wrappedValue = normalized[0]
                account2Path.wrappedValue = normalized[1]
                account3Path.wrappedValue = normalized[2]
                account4Path.wrappedValue = normalized[3]
            }
        )
        self._launchAtLogin = launchAtLogin
        self.launchAtLoginService = launchAtLoginService
        self._notchDisplayStyle = notchDisplayStyle
        self._showAccountLabels = showAccountLabels
        self._activityNotificationDurationSeconds = activityNotificationDurationSeconds
        self._enabledAccountIDs = enabledAccountIDs
        self._accountDisplayOrder = accountDisplayOrder
        self._accountDisplayNames = accountDisplayNames
        self._accountNamesDraft = State(initialValue: accountDisplayNames.wrappedValue)
        self._notificationDelivery = ObservedObject(wrappedValue: notificationDelivery)
        self.onRetryNotificationAuthorization = onRetryNotificationAuthorization
        self.onSendNotificationTest = onSendNotificationTest
        self.onOpenNotificationSettings = onOpenNotificationSettings
        self.onConnectAccount = onConnectAccount
        self._refreshIntervalDraft = State(initialValue: RefreshIntervalDraft(value: refreshIntervalMinutes.wrappedValue))
        self._accountPathsDraft = State(initialValue: AccountPathsDraft(paths: [
            account1Path.wrappedValue,
            account2Path.wrappedValue,
            account3Path.wrappedValue,
            account4Path.wrappedValue,
        ]))
        self._enabledAccountDraft = State(
            initialValue: Self.normalizedEnabledAccountIDs(enabledAccountIDs.wrappedValue)
        )
        self._accountDisplayOrderDraft = State(
            initialValue: Self.normalizedDisplayOrder(accountDisplayOrder.wrappedValue)
        )
        self.accountPathValidator = accountPathValidator
    }

    /// 목적: 계정 표시·경로·갱신·시작 설정 화면 구성
    public var body: some View {
        VStack(spacing: 0) {
            SettingsTabSelector(selection: $navigation.selectedTab)
                .frame(height: 68)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)

            ZStack {
                settingsTabPage(.general) { generalSections }
                    .id(navigation.updateRequest)
                settingsTabPage(.accounts) { accountSections }
                settingsTabPage(.quota) { quotaSections }
                settingsTabPage(.display) { displaySections }
                settingsTabPage(.notifications) { notificationSections }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(
            minWidth: Self.minimumWindowSize.width,
            idealWidth: Self.defaultWindowSize.width,
            minHeight: Self.minimumWindowSize.height,
            idealHeight: Self.defaultWindowSize.height
        )
        .buttonStyle(.appAction)
        .task(id: LegacyScan(folders: legacyFolders, revision: cleanupRevision)) { await reloadLegacyHomes() }
        .onAppear {
            accountPathsDraft.synchronize(paths: accountPaths)
            synchronizeAccountDisplayDrafts()
        }
        .onChange(of: refreshIntervalMinutes) { previous, current in
            if refreshIntervalDraft.text == String(previous) {
                refreshIntervalDraft = RefreshIntervalDraft(value: current)
            }
        }
        .onChange(of: accountDisplayNames) { previous, names in
            accountNamesDraft = Self.mergingNameDrafts(accountNamesDraft, previous: previous, current: names)
        }
        .onChange(of: accountPaths) { _, paths in accountPathsDraft.synchronize(paths: paths) }
        .onChange(of: enabledAccountIDs) { _, _ in synchronizeAccountDisplayDrafts() }
        .onChange(of: accountDisplayOrder) { _, _ in synchronizeAccountDisplayDrafts() }
    }

    /// 탭별 초안과 스크롤 위치를 유지하는 설정 폼 구성
    private func settingsTabPage<Content: View>(
        _ tab: SettingsTab,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isSelected = navigation.selectedTab == tab
        return settingsForm(content: content)
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .disabled(!isSelected)
            .accessibilityHidden(!isSelected)
            .zIndex(isSelected ? 1 : 0)
    }

    /// 긴 탭도 창 크기 안에서 스크롤할 수 있는 공통 폼 구성
    private func settingsForm<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Form(content: content)
            .formStyle(.grouped)
            .padding(8)
    }

    /// 업데이트·로그인 실행·앱 정보 구성
    @ViewBuilder private var generalSections: some View {
        if let appUpdateStore { appUpdateStore }

        Section {
            if let launchAtLoginService {
                LaunchAtLoginSettingsView(service: launchAtLoginService) { enabled in
                    launchAtLogin = enabled
                }
            } else {
                Toggle(Self.launchAtLoginLabel, isOn: $launchAtLogin)
            }
            Text("로그인하면 앱이 자동으로 실행됩니다.\n승인이 필요하면 시스템 설정에서 ‘로그인 항목’을 여세요.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("앱 실행")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(Self.footerText)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if appUpdateStore == nil {
                    Text("버전 \(appVersion)")
                        .foregroundStyle(.secondary)
                }
                Link(destination: URL(string: "https://github.com/jh-shi-n/llm_quota_checker")!) {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left.slash.chevron.right")
                        Text("GitHub")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9, weight: .medium))
                    }
                }
                .help("https://github.com/jh-shi-n/llm_quota_checker")
                .accessibilityLabel("GitHub 프로젝트 저장소 열기")
            }
            .font(.caption)
        }
    }

    /// 경로 초안과 계정 표시·이름·순서 구성
    @ViewBuilder private var accountSections: some View {
        Section(Self.accountPathSectionTitle) {
            Button("계정 연결 가이드", action: onConnectAccount)
            if let configs = connectionPreferences?.accountConfigs {
                if Set(configs.filter(\.isConfigured).map(\.provider)).count < configs.filter(\.isConfigured).count {
                    Text("한 기기에서 같은 서비스의 유료 계정을 여러 개 쓰시나요?\n해당 서비스의 이용 규정을 확인하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            ForEach(0..<Self.accountPathCount, id: \.self) { index in
                VStack(alignment: .leading, spacing: 4) {
                    let stored = connectionPreferences?.slots.first { $0.index == index + 1 }
                    let draft = accountPathsDraft.paths[index]
                    let saved = Self.paddedAccountPaths(accountPaths)[index]
                    let pending = stored?.pendingPath == draft && draft == saved
                    HStack {
                        Text(SettingsAccountLabel.slot("C\(index + 1)"))
                            .font(.caption.weight(.semibold)).frame(width: 36)
                        SettingsProviderBadge(path: draft, stored: stored)
                            .font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                            .frame(width: 62, alignment: .leading)
                        TextField("계정 폴더 경로", text: pathBinding(at: index), prompt: Text("폴더 선택 또는 경로 입력"))
                            .lineLimit(1).truncationMode(.middle)
                            .labelsHidden()
                            .accessibilityLabel("슬롯\(index + 1) 계정 폴더 경로")
                            .help(draft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(commitAccountPathsDraft)
                        Button("폴더 선택") { chooseAccountDirectory(at: index) }
                    }
                    if accountPathsDraft.conflicts.contains(index) {
                        Text("편집 중에 이 슬롯의 저장 경로가 바뀌었습니다.").foregroundStyle(.orange).font(.caption)
                        Text(saved.isEmpty ? "현재 빈 슬롯" : saved)
                            .lineLimit(1).truncationMode(.middle).help(saved).font(.caption).textSelection(.enabled)
                        HStack {
                            Button("저장된 경로 사용") { accountPathsDraft.resolve(index, keepDraft: false) }
                            Button("입력 유지") { accountPathsDraft.resolve(index, keepDraft: true) }
                        }
                    } else if pending {
                        HStack {
                            Text("이전 폴더의 서비스를 확인할 때까지 조회를 보류합니다.").font(.caption)
                            Button("서비스 확인") {
                                guard connectionPreferences?.slots.first(where: { $0.index == index + 1 })?.pendingPath == draft,
                                      accountPathsDraft.paths[index] == draft else { return }
                                onConfirmLegacy(index)
                            }
                        }
                    }
                    legacyCleanup(at: index, saved: saved)
                    if let validation = accountPathsDraft.validationErrors[index],
                       let message = validation.userMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("account-path-error-\(index + 1)")
                    }
                }
            }
            HStack {
                Button("경로 적용", action: commitAccountPathsDraft)
                    .disabled(!accountPathsDraft.edited || !accountPathsDraft.conflicts.isEmpty)
                Button("경로 편집 취소", action: synchronizeAccountPathDrafts)
                    .disabled(accountPathsDraft.paths == Self.paddedAccountPaths(accountPaths))
            }
            Text("‘경로 적용’ 또는 Enter를 누르면 경로가 저장됩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            AccountPathHelpView(instructions: "Codex 또는 Claude CLI에 아래 요청을 붙여 넣으세요.\n응답에 나온 경로를 입력하세요.\n‘경로 적용’을 누르세요.")
        }

        Section("계정 표시·이름·순서") {
            AccountOrderEditor(
                order: Binding(get: { normalizedAccountDisplayOrder }, set: { updateAccountDisplayOrder($0) }),
                names: accountDisplayNames,
                enabledAccountIDs: Binding(get: { enabledAccountDraft }, set: { ids in
                    enabledAccountDraft = Self.applyDisplayChange(ids, binding: $enabledAccountIDs)
                }),
                nameDrafts: $accountNamesDraft,
                onCommitNames: commitAccountNames
            )
            HStack {
                Button("이름 적용", action: commitAccountNames)
                    .accessibilityIdentifier("apply-account-names")
                    .disabled(accountNamesDraft == accountDisplayNames)
                Button("이름 편집 취소") { accountNamesDraft = accountDisplayNames }
                    .disabled(accountNamesDraft == accountDisplayNames)
            }
            Text("선택한 계정은 왼쪽부터 두 개씩 표시됩니다.\n순서를 바꾸려면 손잡이를 드래그하세요.\n모두 숨겨도 상단바 아이콘에서 설정을 열 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            Text("문자, 숫자, 공백을 합해 14자까지 입력하세요.\n이름을 비우면 기본 이름이 표시됩니다.\n‘이름 적용’ 또는 Enter를 누르면 저장됩니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// 노치·계정 이름·토큰 그래프 표시 구성
    @ViewBuilder private var displaySections: some View {
        NotchDisplayStyleSettingsSection(selection: $notchDisplayStyle)
        Section("계정 이름") {
            Toggle("계정 이름 표시", isOn: $showAccountLabels)
            Text("노치에 계정 이름을 표시합니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let preferences = connectionPreferences {
            Section("한도 소수점 자릿수") {
                SettingsPreferencesHost(preferences: preferences) { store in
                    ForEach(store.accountDisplayOrder, id: \.self) { slot in
                        HStack {
                            Text(SettingsAccountLabel.slot(slot)).monospaced()
                            if let name = store.accountDisplayNames[slot] {
                                Text(name).lineLimit(1).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("\(slot) 한도 소수점 자릿수", selection: Binding(
                                get: { store.quotaDecimalPlaces[slot, default: 0] },
                                set: { store.updateQuotaDecimalPlaces($0, for: slot) }
                            )) {
                                Text("정수").tag(0)
                                Text("1자리").tag(1)
                                Text("2자리").tag(2)
                            }
                            .labelsHidden().pickerStyle(.segmented).frame(width: 190)
                            .accessibilityIdentifier("quota-decimals-\(slot)")
                        }
                    }
                }
                Text("노치와 계정 상세에 표시할 잔여율을 슬롯별로 반올림합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("활성 세션") {
                SettingsPreferencesHost(preferences: preferences) { store in
                    Toggle("연결된 CLI 표시", isOn: Binding(get: { store.linkedSessions },
                        set: { store.updateLinkedSessions($0) }))
                }
                Text("계정 상세를 열면 이 Mac에서 연결된 CLI를 확인합니다.\n세션 ID와 프로세스 관계를 사용합니다.\n명령 인자와 대화 내용은 수집하지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        TokenUsageSettingsSection(options: $tokenUsageOptions)
    }

    @ViewBuilder private var notificationSections: some View {
        notificationPermissionSection
        Section(Self.activitySectionTitle) {
            Picker(Self.activityNotificationDurationLabel, selection: activityNotificationDurationBinding) {
                ForEach(Self.minimumActivityNotificationDurationSeconds...Self.maximumActivityNotificationDurationSeconds, id: \.self) { seconds in
                    Text("\(seconds)초").tag(seconds)
                }
            }
            .pickerStyle(.menu)
            Text("표시 시간은 1~10초입니다.\n기본값은 3초입니다.\n선택한 시간은 다음 활동 알림부터 적용됩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

    }

    @ViewBuilder private var quotaSections: some View {
        Section(Self.refreshSectionTitle) {
            Toggle("주기 조회", isOn: $automaticRefreshEnabled)
            Text("주기 조회를 꺼도 알림은 유지됩니다.\n앱 시작, 잠자기 해제, 한도 초기화 시에는 다시 조회합니다.")
                .font(.caption).foregroundStyle(.secondary)
            Picker("새로고침 간격", selection: refreshIntervalBinding) {
                if !Self.refreshIntervalOptions.contains(refreshIntervalMinutes) {
                    Text("직접 입력: \(refreshIntervalMinutes)분").tag(refreshIntervalMinutes)
                }
                ForEach(Self.refreshIntervalOptions, id: \.self) { minutes in
                    Text("\(minutes)분").tag(minutes)
                }
            }
            .pickerStyle(.menu)

            HStack {
                Text("직접 입력")
                Spacer()
                TextField("분", text: refreshIntervalDraftBinding)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitRefreshIntervalDraft)

            }
            Text("1~60분을 입력하세요.\nEnter를 누르면 모든 계정에 적용됩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Section(Self.quotaResetNotificationSectionTitle) {
            Picker("초기화 사전 알림", selection: $resetReminderMinutes) {
                Text("끔").tag(0)
                Text("10분 전").tag(10)
                Text("5분 전").tag(5)
                Text("3분 전").tag(3)
            }
            Text("초기화 시각이 되면 한도를 다시 조회합니다.\n사전 알림을 꺼도 초기화 시각에는 알림을 보냅니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let preferences = connectionPreferences,
           preferences.slots.contains(where: {
               guard let capabilities = $0.connection?.provider.capabilities else { return false }
               return capabilities.windowAnchorPing && capabilities.pingPolicy == .selectableModel
           }) {
            Section("Codex 초기화 시간 설정") {
                Toggle(Self.automaticPingLabel, isOn: Binding(
                    get: { preferences.automaticResetPingEnabled },
                    set: { preferences.updateAutomaticResetPing($0) }
                ))
                Text("모든 Codex 계정에 적용되며 실제 사용량이 발생합니다.").font(.caption).foregroundStyle(.secondary)
                let slug = modelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                let luna = modelSlugs.filter { $0.lowercased().contains("luna") }
                HStack {
                    TextField("최신 Luna 자동 선택", text: $modelDraft)
                    if !luna.isEmpty {
                        Menu("Luna 목록") {
                            ForEach(luna, id: \.self) { slug in
                                Button(slug) { modelDraft = slug }
                            }
                        }.fixedSize()
                    }
                    Button("적용") { preferences.updatePingModel(modelDraft) }
                        .disabled(!slug.isEmpty && !PingModelSelection.isValid(slug))
                    Button("자동") { modelDraft = ""; preferences.updatePingModel("") }
                }
                .onAppear { if case .fixed(let slug) = preferences.pingModel { modelDraft = slug } }
                .task(id: navigation.selectedTab) {
                    guard navigation.selectedTab == .quota else { return }
                    let slugs = await loadModelSlugs()
                    if !Task.isCancelled { modelSlugs = slugs }
                }
                if !slug.isEmpty && !modelSlugs.isEmpty && !modelSlugs.contains(slug) {
                    Text("최근 CLI 카탈로그에 없는 모델입니다.").font(.caption).foregroundStyle(.orange)
                }
                Text("직접 입력한 모델이 CLI 카탈로그에 없으면 Ping을 보내지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if let preferences = connectionPreferences {
            ForEach(ProviderRegistry.providers.filter { descriptor in
                descriptor.capabilities.windowAnchorPing && descriptor.capabilities.pingPolicy == .automaticModel
                    && preferences.slots.contains { $0.connection?.provider == descriptor.id }
            }, id: \.id) { descriptor in
                Section("\(descriptor.displayName) 초기화 시간 설정") {
                    Toggle(Self.automaticPingLabel, isOn: Binding(
                        get: { preferences.automaticPingEnabled(for: descriptor.id) },
                        set: { preferences.updateAutomaticResetPing($0, for: descriptor.id) }
                    ))
                    Text("현재 로그인한 계정의 경량 모델로 한 번 요청합니다. 실제 토큰을 사용하며 주간 잔량이 10% 이하이거나 잔량 미확인 시 건너뜁니다.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 알림 탭 상단의 macOS 권한·테스트 요청 기록 및 관련 동작 구성
    private var notificationPermissionSection: some View {
        Section(Self.notificationPermissionSectionTitle) {
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent("알림 권한") {
                    if notificationDelivery.status.authorization == .denied {
                        Label(notificationAuthorizationText, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else {
                        Text(notificationAuthorizationText)
                    }
                }
                LabeledContent("최근 테스트", value: Self.notificationTestRecordText(requestedAt: notificationDelivery.lastTestRequestedAt, outcome: notificationDelivery.lastTestOutcome, error: notificationDelivery.lastTestError))
                    .foregroundStyle(.secondary)
                if let error = notificationDelivery.status.authorizationError {
                    Text("권한 오류: \(error)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let error = notificationDelivery.status.deliveryError {
                    Text("전달 오류: \(error)")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            HStack {
                Button(notificationDelivery.status.authorization == .notRequested ? "권한 요청" : "권한 다시 확인", action: onRetryNotificationAuthorization)
                    .disabled(notificationControlsUnavailable)
                Button("테스트 알림", action: onSendNotificationTest)
                    .disabled(!notificationDelivery.canSendTest)
                if notificationDelivery.status.authorization == .denied {
                    Button("알림 설정 열기", action: onOpenNotificationSettings).buttonStyle(.appPrimary)
                } else {
                    Button("알림 설정 열기", action: onOpenNotificationSettings)
                        .disabled(notificationControlsUnavailable)
                }
            }
            Text(permissionHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 설치 앱의 번들 버전·빌드 번호 및 테스트 접미사 표시
    private var appVersion: String {
        AppVersion.display
    }

    private var refreshIntervalBinding: Binding<Int> {
        Binding(
            get: { refreshIntervalMinutes },
            set: { value in
                let normalized = RefreshService.normalizedIntervalMinutes(value)
                refreshIntervalMinutes = normalized
                refreshIntervalDraft = RefreshIntervalDraft(value: refreshIntervalMinutes)
            }
        )
    }

    private var refreshIntervalDraftBinding: Binding<String> {
        Binding(
            get: { refreshIntervalDraft.text },
            set: { refreshIntervalDraft.replace(text: $0) }
        )
    }

    private var activityNotificationDurationBinding: Binding<Int> {
        Binding(
            get: { activityNotificationDurationSeconds },
            set: {
                activityNotificationDurationSeconds = PreferencesStore
                    .normalizedActivityNotificationDurationSeconds($0)
            }
        )
    }

    /// 목적: 권한 상태의 사용자 표시 문구 제공
    private var permissionHelp: String {
        switch notificationDelivery.status.authorization {
        case .denied:
            "‘알림 설정 열기’를 누르세요.\nLLM Quota Checker의 알림을 허용하세요.\n앱에서 ‘권한 다시 확인’을 누르세요."
        case .authorized, .provisional, .ephemeral:
            "‘테스트 알림’을 누르면 이 Mac에 알림을 보냅니다.\n최근 테스트는 마지막 전송 요청을 표시합니다."
        case .unavailable: "알림을 확인하려면 설치한 앱을 실행하세요."
        case .error, .unknown: "‘권한 다시 확인’을 눌러 현재 상태를 확인하세요."
        case .checking: "알림 권한을 확인하고 있습니다."
        case .notRequested: Self.notificationPermissionHelp
        }
    }

    private var notificationAuthorizationText: String {
        switch notificationDelivery.status.authorization {
        case .checking: "확인 중"
        case .notRequested: "요청 전"
        case .denied: "허용 안 됨"
        case .authorized: "허용됨"
        case .provisional: "조용한 알림만 임시 허용됨"
        case .ephemeral: "일시 허용됨"
        case .unavailable: "확인 불가"
        case .unknown: "알 수 없음"
        case .error: "조회 실패"
        }
    }

    /// 테스트 미요청·전송 중·전송 성공 시각 또는 실패 원인 표시
    public static func notificationTestRecordText(
        requestedAt: Date?, outcome: QuotaResetNotificationOutcome = .testDelivered, error: String? = nil
    ) -> String {
        guard let requestedAt else { return "테스트 기록 없음" }
        if outcome == .testFailed { return "요청 실패\n\(error ?? "알림 요청을 전송하지 못했습니다.")" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let label = outcome == .testDelivered ? "요청 전송됨" : "요청 전송 중"
        return "\(label) [\(formatter.string(from: requestedAt))]"
    }

    /// 목적: 앱 번들과 권한 상태에 따른 알림 동작 버튼 활성 여부
    private var notificationControlsUnavailable: Bool {
        switch notificationDelivery.status.authorization {
        case .checking, .unavailable:
            true
        case .notRequested, .denied, .authorized, .provisional, .ephemeral, .unknown, .error:
            false
        }
    }

    /// 입력 완료 시 이름 제한 적용 및 내부 슬롯과 분리한 일괄 저장
    private func commitAccountNames() {
        accountDisplayNames = accountNamesDraft.reduce(into: [:]) { names, entry in
            let name = AccountDisplayName.normalized(entry.value)
            if !name.isEmpty { names[entry.key] = name }
        }
        accountNamesDraft = accountDisplayNames
    }

    /// 외부 이름 변경 시 미편집 슬롯만 동기화하여 입력 중 초안 보존
    static func mergingNameDrafts(_ drafts: [String: String], previous: [String: String], current: [String: String]) -> [String: String] {
        var result = drafts
        for id in PreferencesStore.stableAccountIDs where (drafts[id] ?? "") == (previous[id] ?? "") {
            result[id] = current[id]
        }
        return result
    }

    /// 목적: 표시 순서를 표준 계정 ID의 완전한 순열로 제공
    private var normalizedAccountDisplayOrder: [String] {
        Self.normalizedDisplayOrder(accountDisplayOrderDraft)
    }

    /// 목적: 활성 계정·표시 순서 초안을 외부 바인딩과 동기화
    private func synchronizeAccountDisplayDrafts() {
        let enabledIDs = Self.normalizedEnabledAccountIDs(enabledAccountIDs)
        if enabledAccountDraft != enabledIDs {
            enabledAccountDraft = enabledIDs
        }
        if enabledAccountIDs != enabledIDs {
            enabledAccountIDs = enabledIDs
        }

        let displayOrder = Self.normalizedDisplayOrder(accountDisplayOrder)
        if accountDisplayOrderDraft != displayOrder {
            accountDisplayOrderDraft = displayOrder
        }
        if accountDisplayOrder != displayOrder {
            accountDisplayOrder = displayOrder
        }
    }

    /// 목적: 계정 표시 순서를 정규화해 초안·호출자 바인딩에 반영
    private func updateAccountDisplayOrder(_ ids: [String]) {
        let normalized = Self.normalizedDisplayOrder(ids)
        accountDisplayOrderDraft = Self.applyDisplayChange(normalized, binding: $accountDisplayOrder)
    }

    /// 저장 실패 시 복원된 실제 설정값을 화면 초안에 반환
    @MainActor
    static func applyDisplayChange(_ values: [String], binding: Binding<[String]>) -> [String] {
        binding.wrappedValue = values
        return binding.wrappedValue
    }

    /// 목적: 활성 계정 ID의 대문자 표준화·중복 제거
    private static func normalizedEnabledAccountIDs(_ ids: [String]) -> [String] {
        let stableIDs = PreferencesStore.stableAccountIDs
        var normalized: [String] = []
        for rawID in ids {
            let accountID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard stableIDs.contains(accountID), !normalized.contains(accountID) else { continue }
            normalized.append(accountID)
        }
        return normalized
    }

    /// 목적: 중복·미지원 ID를 제거하고 누락 계정을 기본 순서로 추가
    private static func normalizedDisplayOrder(_ ids: [String]) -> [String] {
        let stableIDs = PreferencesStore.stableAccountIDs
        var normalized = normalizedEnabledAccountIDs(ids)
        let missingIDs = stableIDs.filter { !normalized.contains($0) }
        normalized.append(contentsOf: missingIDs)
        return normalized
    }

    /// 목적: 직접 입력한 갱신 간격의 유효값 반영
    private func commitRefreshIntervalDraft() {
        guard let value = refreshIntervalDraft.commit() else {
            refreshIntervalDraft = RefreshIntervalDraft(value: refreshIntervalMinutes)
            return
        }
        refreshIntervalMinutes = value
        refreshIntervalDraft = RefreshIntervalDraft(value: refreshIntervalMinutes)
    }

    /// 적용 전까지 초안만 갱신하는 계정 경로 바인딩
    private func pathBinding(at index: Int) -> Binding<String> {
        Binding(
            get: { accountPathsDraft.paths[index] },
            set: { accountPathsDraft.replace(at: index, text: $0) }
        )
    }

    /// 숨김 폴더를 포함한 사용자 선택 경로를 편집 초안에만 반영
    private func chooseAccountDirectory(at index: Int) {
        guard let selected = AccountFolderPicker.choose(currentPath: accountPathsDraft.paths[index]) else { return }
        accountPathsDraft.replace(at: index, text: selected)
    }

    @ViewBuilder private func legacyCleanup(at index: Int, saved: String) -> some View {
        let id = PreferencesStore.stableAccountIDs[index]
        if let config = connectionPreferences?.accountConfigs.first(where: { $0.id == id }),
           config.isConfigured, config.provider.capabilities.legacyCleanup, legacyHomes.contains(config.home) {
            HStack {
                Text("이전 버전에서 설치한 파일이 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("파일 정리…") {
                    guard accountPathsDraft.canClean(at: index, saved: Self.paddedAccountPaths(accountPaths)[index]),
                          connectionPreferences?.accountConfigs.contains(config) == true else { return }
                    clean(config.home)
                    cleanupRevision += 1
                }
                .accessibilityLabel("\(SettingsAccountLabel.slot(id)) 이전 버전 파일 정리")
                .disabled(!accountPathsDraft.canClean(at: index, saved: saved))
                .help("정리할 항목과 백업 위치를 먼저 확인합니다.")
            }
        }
    }

    private var legacyFolders: [URL] {
        (connectionPreferences?.accountConfigs ?? []).filter {
            $0.isConfigured && $0.provider.capabilities.legacyCleanup
        }.map(\.home)
    }

    private func reloadLegacyHomes() async {
        let homes = legacyFolders
        let canClean = canClean
        let scan = Task.detached(priority: .utility) {
            Set(homes.filter { !Task.isCancelled && canClean($0) })
        }
        let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        if !Task.isCancelled && homes == legacyFolders { legacyHomes = found }
    }

    private func commitAccountPathsDraft() {
        accountPathsDraft.synchronize(paths: accountPaths)
        guard let paths = accountPathsDraft.commit(validator: accountPathValidator),
              paths != Self.paddedAccountPaths(accountPaths) else { return }
        accountPaths = paths
    }

    /// 외부 경로 변경 또는 편집 취소 시 저장된 경로로 초안 복원
    private func synchronizeAccountPathDrafts() {
        accountPathsDraft = AccountPathsDraft(paths: accountPaths)
    }

    /// 목적: 네 경로 편집을 위한 입력 배열 길이 보정
    nonisolated private static func paddedAccountPaths(_ paths: [String]) -> [String] {
        let prefix = Array(paths.prefix(accountPathCount))
        return prefix + Array(repeating: "", count: max(0, accountPathCount - prefix.count))
    }
}
