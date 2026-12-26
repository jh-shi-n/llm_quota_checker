import Combine
import Foundation
import QuotaCore

/// Discover folders locally. Only a checked row and an explicit action may query a service or add an account.
@MainActor
public final class AccountConnectionGuide: ObservableObject {
    public enum Page: Equatable { case introduction, accounts, complete }
    public enum Registration { case saved(String), failed(String) }
    public enum Status: Equatable { case ready, checking, failed, connected, savedFolder, existing }
    public struct Candidate: Identifiable {
        public let id = UUID()
        public let provider: AccountProvider
        public fileprivate(set) var path: String
        public fileprivate(set) var selected = false
        public fileprivate(set) var status: Status = .ready
        public fileprivate(set) var detail: String?
        public fileprivate(set) var account: AccountSnapshot?
        public fileprivate(set) var slot: String?
        fileprivate var verifiedFolder: SetupFolderIdentity?
        public var canSaveFolder: Bool {
            status == .failed && verifiedFolder != nil && !provider.capabilities.usesCurrentLogin
        }
        public var isSaved: Bool { status == .connected || status == .savedFolder }
        public var locked: Bool { isSaved || status == .existing }
    }

    @Published public private(set) var page: Page
    @Published public private(set) var candidates = [Candidate]()
    @Published public private(set) var isChecking = false
    @Published public private(set) var waiting = false
    @Published public private(set) var message: String?
    public let isRecovery: Bool
    private let validator: AccountPathValidator
    private let checker: AccountSetupChecker
    private let detect: (URL) -> [AccountProvider]
    private let registeredPaths: () -> [String]
    private let register: (String, AccountProvider) -> Registration
    private let didRegister: () -> Void
    private var network: AccountSnapshotStore.NetworkState
    private var pending = [UUID]()
    private var current: AccountSetupModel?
    private var task: Task<Void, Never>?
    private var revision = 0
    private var changed = false
    private var closed = false

    public init(start: Page = .introduction, isRecovery: Bool = false,
                validator: AccountPathValidator = .live,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                network: AccountSnapshotStore.NetworkState = .online,
                registeredPaths: @escaping () -> [String],
                detect: @escaping (URL) -> [AccountProvider] = { ProviderRegistry.detect($0) },
                checker: @escaping AccountSetupChecker,
                register: @escaping (String, AccountProvider) -> Registration,
                didRegister: @escaping () -> Void) {
        self.page = start
        self.isRecovery = isRecovery
        self.validator = validator
        self.network = network
        self.checker = checker
        self.detect = detect
        self.register = register
        self.registeredPaths = registeredPaths
        self.didRegister = didRegister
        let existing = registered
        for service in ProviderRegistry.providers {
            let path = validator.homeDirectory.appendingPathComponent(service.defaultFolder).path
            if service.capabilities.usesCurrentLogin {
                let status: Status = existing.contains(identity(path)) ? .existing : .ready
                candidates.append(Candidate(provider: service.id, path: path, status: status))
                continue
            }
            var seen = existing
            let folders = [path, environment[service.environmentKey]].compactMap { $0 }
                .map(validator.normalizedPath).filter {
                    $0.hasPrefix("/") && validator.validate($0) == .valid && seen.insert(identity($0)).inserted
                }
            let suggested = folders.isEmpty ? [existing.contains(identity(path)) ? "" : path] : folders
            candidates += suggested.map { Candidate(provider: service.id, path: $0) }
        }
    }

    private func identity(_ path: String) -> String {
        URL(fileURLWithPath: validator.normalizedPath(path)).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private var registered: Set<String> {
        Set(registeredPaths().filter { !$0.isEmpty }.map(identity))
    }

    public var remaining: Int { max(0, SlotLayout.capacity - registeredPaths().filter { !$0.isEmpty }.count) }
    public var busy: Bool { waiting || isChecking }
    public var selectedCount: Int { candidates.filter(\.selected).count }
    public var savedCount: Int { candidates.filter(\.isSaved).count }
    public var connectedCount: Int { candidates.filter { $0.status == .connected }.count }
    public var failedCount: Int { candidates.filter { $0.status == .failed }.count }
    public var results: [Candidate] {
        guard page == .complete else { return candidates }
        return candidates.filter(\.isSaved).sorted { ($0.slot ?? "") < ($1.slot ?? "") }
    }
    public var shouldOnlyRetry: Bool {
        selectedCount > 0 && !candidates.contains { $0.selected && $0.status != .failed }
    }
    public var canEnter: Bool {
        !closed && !busy && savedCount > 0 && (selectedCount == 0 || shouldOnlyRetry)
    }
    public var canStart: Bool {
        page == .accounts && !closed && !isChecking && !waiting && selectedCount > 0 && selectedCount <= remaining
    }
    public var canAddFolder: Bool {
        remaining > 0 && candidates.filter { !$0.locked && !$0.provider.capabilities.usesCurrentLogin }.count < SlotLayout.capacity
    }

    public func showIntroduction() {
        guard !closed, !busy else { return }
        page = .introduction
    }

    public func showAccounts() {
        guard !closed else { return }
        page = .accounts
    }

    public func toggle(_ id: UUID, selected: Bool) {
        guard let index = editableIndex(id) else { return }
        if selected && !candidates[index].selected && selectedCount >= remaining {
            message = "빈 슬롯이 부족합니다.\n계정은 최대 \(SlotLayout.capacity)개까지 연결할 수 있습니다."
            return
        }
        candidates[index].selected = selected
        if !selected && candidates[index].status == .failed {
            candidates[index].detail = nil
            candidates[index].status = .ready
            candidates[index].verifiedFolder = nil
        }
        message = nil
    }

    public func changePath(_ id: UUID, to path: String) {
        guard let index = editableIndex(id) else { return }
        candidates[index].path = path
        candidates[index].status = .ready
        candidates[index].detail = nil
        candidates[index].verifiedFolder = nil
        message = nil
    }

    public func addFolder(for service: ProviderDescriptor) {
        guard page == .accounts, !closed, !busy, remaining > 0, canAddFolder,
              !service.capabilities.usesCurrentLogin else { return }
        candidates.append(Candidate(provider: service.id, path: ""))
    }

    private func editableIndex(_ id: UUID) -> Int? {
        guard !closed, page == .accounts, !busy, let index = candidates.firstIndex(where: { $0.id == id }),
              !candidates[index].locked else { return nil }
        return index
    }

    @discardableResult
    public func connect(only id: UUID? = nil) -> Task<Void, Never>? {
        guard !closed, page == .accounts, !isChecking, !waiting else { return nil }
        let chosen = candidates.filter { item in
            !item.locked && (id.map { $0 == item.id && item.status == .failed } ?? item.selected)
        }
        guard remaining > 0, chosen.count <= remaining else {
            message = "빈 슬롯이 부족합니다.\n설정에서 기존 연결을 확인해 주세요."
            return nil
        }
        guard !chosen.isEmpty else {
            message = "연결할 계정을 선택해 주세요."
            return nil
        }
        var seen = registered
        for item in chosen where !validator.normalizedPath(item.path).isEmpty {
            guard seen.insert(identity(item.path)).inserted else {
                message = "같은 폴더가 이미 연결되었거나 두 번 선택되었습니다."
                return nil
            }
        }
        pending = chosen.map(\.id)
        return resume()
    }

    @discardableResult
    public func networkChanged(_ state: AccountSnapshotStore.NetworkState) -> Task<Void, Never>? {
        guard !closed, network != state else { return nil }
        network = state
        guard !pending.isEmpty else { return nil }
        interrupt()
        return resume()
    }

    private func resume() -> Task<Void, Never>? {
        guard network == .online else {
            waiting = true
            message = network == .pending ? "네트워크 상태를 확인하고 있습니다…"
                : "오프라인입니다.\n연결되면 확인하지 못한 계정부터 다시 시작합니다."
            flush()
            return nil
        }
        waiting = false
        isChecking = true
        message = nil
        let token = revision
        let previous = task
        let task = Task { [weak self] in
            // Some CLIs finish asynchronously after cancellation. Never overlap an old and a retried query.
            await previous?.value
            guard let self, self.revision == token else { return }
            guard !Task.isCancelled else { self.stop(); return }
            await self.verifyNext(token: token)
        }
        self.task = task
        return task
    }

    private func verifyNext(token: Int) async {
        while let id = pending.first, let index = candidates.firstIndex(where: { $0.id == id }) {
            guard revision == token, !closed else { return }
            var row = candidates[index]
            row.status = .checking
            row.detail = nil
            row.verifiedFolder = nil
            candidates[index] = row
            let check = AccountSetupModel(validator: validator, checker: checker)
            check.detect = detect
            check.path = row.path
            check.selectedProvider = row.provider
            current = check
            await check.checkConnection()
            guard revision == token, !closed else { return }
            guard !Task.isCancelled else { stop(); return }
            current = nil
            pending.removeFirst()
            if let account = check.connectedAccount, let path = check.beginRegistration() {
                save(index, path: path, account: account)
            } else {
                row.status = .failed
                row.detail = check.message ?? "연결하지 못했습니다.\n계정과 폴더를 다시 확인해 주세요."
                row.verifiedFolder = check.canFinish ? check.verifiedFolder : nil
                candidates[index] = row
            }
        }
        task = nil
        isChecking = false
        flush()
        summarize()
    }

    /// A recognized folder without a successful quota response requires its own explicit save.
    public func saveFolder(_ id: UUID) {
        guard !isChecking, !waiting, let index = editableIndex(id), candidates[index].canSaveFolder else { return }
        let path = validator.normalizedPath(candidates[index].path)
        guard candidates[index].verifiedFolder == SetupFolderIdentity(path), validator.validate(path) == .valid,
              detect(URL(fileURLWithPath: path)).contains(candidates[index].provider) else {
            candidates[index].detail = "폴더가 변경되었습니다.\n다시 확인해 주세요."
            candidates[index].verifiedFolder = nil
            return
        }
        save(index, path: path, account: nil)
        flush()
        summarize()
    }

    private func save(_ index: Int, path: String, account: AccountSnapshot?) {
        var row = candidates[index]
        guard remaining > 0, !registered.contains(identity(path)) else {
            row.status = .failed
            row.detail = "이미 연결한 폴더이거나 빈 슬롯이 없습니다.\n설정을 확인해 주세요."
            candidates[index] = row
            return
        }
        switch register(path, row.provider) {
        case .saved(let slot):
            changed = true
            row.selected = false
            row.path = path
            row.slot = slot
            row.status = account == nil ? .savedFolder : .connected
            row.account = account
            row.detail = nil
            row.verifiedFolder = nil
        case .failed(let reason):
            row.status = .failed
            row.detail = reason
        }
        candidates[index] = row
    }

    private func summarize() {
        message = nil
        if !candidates.contains(where: { $0.status == .failed }), savedCount > 0, selectedCount == 0 {
            page = .complete
        }
    }

    private func flush() {
        guard changed else { return }
        changed = false
        didRegister()
    }

    private func interrupt() {
        revision += 1
        task?.cancel()
        current?.cancelCheck()
        current = nil
        if let index = candidates.firstIndex(where: { $0.status == .checking }) { candidates[index].status = .ready }
        isChecking = false
        waiting = false
    }

    public func stop() {
        interrupt()
        pending = []
        message = nil
        flush()
    }

    public func close() {
        closed = true
        stop()
    }
}
