import QuotaCore
// 목적: 최초 계정 폴더의 검증·연결 확인·등록 가능 상태 관리
// 이용처: 경로 미등록 상태의 초기 연결 가이드
// 사용방법: 경로 입력 후 checkConnection 호출, 성공 시 registrationPath로 등록값 취득
import Foundation

/// Reject folder replacement even when the new location belongs to the same service.
struct SetupFolderIdentity: Equatable {
    let path: String
    let device: UInt64?
    let file: UInt64?

    init(_ path: String) {
        self.path = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let attributes = try? FileManager.default.attributesOfItem(atPath: self.path)
        device = (attributes?[.systemNumber] as? NSNumber)?.uint64Value
        file = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

public typealias AccountSetupChecker = @Sendable (AccountConfig) async -> AccountSnapshot

/// 실제 경로 저장과 분리된 단일 계정 연결 초안
@MainActor
public final class AccountSetupModel {
    /// 입력 전·확인 중·성공·실패의 화면 상태
    public enum Phase: Equatable, Sendable {
        case idle, checking, connected, failed
    }

    public var path: String = "" {
        didSet {
            if path != oldValue {
                selectedProvider = nil
                cancelCheck()
            }
        }
    }
    public private(set) var phase: Phase = .idle
    public private(set) var message: String?
    public private(set) var registrationError: String?
    public private(set) var connectedAccount: AccountSnapshot?
    public private(set) var isRegistering = false
    public var selectedProvider: AccountProvider? {
        didSet { if oldValue != selectedProvider { cancelCheck() } }
    }

    public var matches: [AccountProvider] {
        let normalized = validator.normalizedPath(path)
        return normalized.isEmpty ? [] : detect(URL(fileURLWithPath: normalized))
    }
    public var detectedProvider: AccountProvider? {
        let detected = matches
        return selectedProvider ?? (detected.count == 1 ? detected.first : nil)
    }
    public private(set) var verifiedProvider: AccountProvider?
    public var canCheck: Bool { !validator.normalizedPath(path).isEmpty && phase != .checking && !isRegistering }
    public var canFinish: Bool {
        guard verifiedPath == validator.normalizedPath(path), let verifiedProvider, !isRegistering else { return false }
        return phase == .connected || (phase == .failed && !verifiedProvider.capabilities.usesCurrentLogin)
    }
    private let validator: AccountPathValidator
    private let checker: AccountSetupChecker
    var detect: (URL) -> [AccountProvider] = { ProviderRegistry.detect($0) }
    private var verifiedPath: String?
    private(set) var verifiedFolder: SetupFolderIdentity?
    private var revision = 0
    private var operation: Task<AccountSnapshot, Never>?
    public init(validator: AccountPathValidator = .live,
                checker: @escaping AccountSetupChecker = { .notConfigured(id: $0.id) }) {
        self.validator = validator
        self.checker = checker
    }

    /// A folder alias must resolve to the home the CLI actually uses for its current login.
    private func loginHome(_ provider: AccountProvider) -> String? {
        guard let descriptor = provider.descriptor, descriptor.capabilities.usesCurrentLogin else { return nil }
        return validator.homeDirectory.appendingPathComponent(descriptor.defaultFolder).path
    }

    /// Verify one explicitly selected folder without modifying account storage.
    public func checkConnection() async {
        guard !isRegistering, phase != .checking, !Task.isCancelled else { return }
        cancelCheck()
        let normalized = validator.normalizedPath(path)
        if let selectedProvider, let expected = loginHome(selectedProvider),
           SetupFolderIdentity(normalized) != SetupFolderIdentity(expected) {
            phase = .failed
            let folder = selectedProvider.descriptor.map { "~/\($0.defaultFolder)" } ?? expected
            message = "현재 로그인에 사용하는 폴더와 다릅니다.\n\(folder) 폴더를 선택하세요."
            return
        }
        let validation = validator.validate(normalized)
        guard validation == .valid else {
            phase = .failed
            message = validation == .missing && selectedProvider?.capabilities.usesCurrentLogin == true
                ? "Antigravity CLI 설치를 확인하세요.\nagy login으로 로그인하세요."
                : validation.userMessage ?? "계정 폴더를 선택해 주세요."
            return
        }
        guard let provider = detectedProvider, matches.contains(provider) else {
            phase = .failed
            if selectedProvider?.capabilities.usesCurrentLogin == true {
                message = "현재 로그인을 찾지 못했습니다.\nagy login으로 로그인하세요.\n‘다시 연결’을 누르세요."
            } else {
                message = selectedProvider.map { "\($0.displayName) 계정 폴더를 확인해 주세요." }
                    ?? (matches.isEmpty ? "지원하지 않는 폴더입니다." : "연결할 서비스를 선택해 주세요.")
            }
            return
        }
        let current = revision
        let folder = SetupFolderIdentity(normalized)
        let home = loginHome(provider) ?? normalized
        guard home == normalized || folder == SetupFolderIdentity(home) else {
            phase = .failed
            message = "현재 로그인에 사용하는 폴더를 선택하세요."
            return
        }
        phase = .checking
        let config = AccountConfig(id: "C1", home: URL(fileURLWithPath: home), position: .left, provider: provider)
        let checker = self.checker
        let task = Task { await checker(config) }
        operation = task
        let account = await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        guard revision == current, normalized == validator.normalizedPath(path) else { return }
        operation = nil
        guard !Task.isCancelled else { cancelCheck(); return }
        guard SetupFolderIdentity(normalized) == folder, home == normalized || SetupFolderIdentity(home) == folder else {
            phase = .failed
            message = "확인 중 폴더가 바뀌었습니다.\n다시 연결해 주세요."
            return
        }
        guard account.status != .normal || account.provider == provider else {
            phase = .failed
            message = "선택한 서비스와 조회한 계정이 일치하지 않습니다."
            return
        }
        verifiedProvider = provider
        verifiedPath = normalized
        verifiedFolder = folder
        guard account.status == .normal else {
            phase = .failed
            let reason = account.errorMessage ?? Self.failureMessage(for: account.status)
            let hint = provider.capabilities.usesCurrentLogin ? "\n현재 로그인을 확인해 주세요." : "\n폴더를 저장하면 다음 조회에서 다시 확인합니다."
            message = reason + hint
            return
        }
        connectedAccount = account
        message = account.email.map { "\($0) 계정의 연결을 확인했습니다." } ?? "계정 연결을 확인했습니다."
        if account.provider.capabilities.loginExpiry, account.primaryUsedPercent == nil, account.secondaryUsedPercent == nil {
            message = "Claude 로그인 확인 완료. 계정을 연결한 뒤 우상단 새로고침으로 사용량을 다시 조회할 수 있습니다."
        }
        phase = .connected
    }

    /// 등록 직전 폴더 존재 여부 재확인; 저장은 앱 호스트에서만 수행
    public func registrationPath() -> String? {
        guard canFinish, let verifiedPath else { return nil }
        let validation = validator.validate(verifiedPath)
        guard validation == .valid, verifiedFolder == SetupFolderIdentity(verifiedPath),
              let verifiedProvider, matches.contains(verifiedProvider) else {
            cancelCheck()
            phase = .failed
            message = validation.userMessage ?? "계정 폴더를 다시 선택해 주세요."
            return nil
        }
        if let home = loginHome(verifiedProvider) {
            guard SetupFolderIdentity(home) == verifiedFolder else {
                cancelCheck()
                phase = .failed
                message = "현재 로그인에 사용하는 폴더를 확인하세요."
                return nil
            }
            return home
        }
        return verifiedPath
    }

    /// 저장·화면 반영 완료 전 중복 등록 및 연결 확인 차단
    public func beginRegistration() -> String? {
        guard let path = registrationPath() else { return nil }
        isRegistering = true
        return path
    }

    /// 저장 실패 안내와 검증된 경로·재시도 가능 초안 유지
    public func reportRegistrationFailure(_ message: String) {
        isRegistering = false
        self.registrationError = message
    }

    /// 입력 변경·창 닫기 시 실행 취소와 성공 상태 폐기
    public func cancelCheck() {
        revision += 1
        operation?.cancel()
        operation = nil
        verifiedProvider = nil
        verifiedPath = nil
        verifiedFolder = nil
        connectedAccount = nil
        message = nil
        registrationError = nil
        isRegistering = false
        phase = .idle
    }

    /// 인증·설치·네트워크 실패의 사용자 안내 변환
    private static func failureMessage(for status: AccountStatus) -> String {
        switch status {
        case .loginRequired: return AppErrorCode.accountAuthentication.message("선택한 폴더의 계정에 로그인한 뒤 다시 확인해 주세요.")
        case .codexNotFound: return AppErrorCode.cliMissing.message("CLI를 찾지 못했습니다. 설치한 뒤 다시 확인해 주세요.")
        case .timeout: return AppErrorCode.cliTimeout.message("연결 확인 시간이 초과되었습니다. 네트워크 상태를 확인하고 다시 시도해 주세요.")
        default: return AppErrorCode.cliTransport.message("할당량을 확인하지 못했습니다. 계정 폴더와 로그인 상태를 확인해 주세요.")
        }
    }
}
