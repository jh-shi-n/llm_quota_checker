import QuotaCore
import QuotaInfrastructure
// 목적: 선택 Claude 폴더의 인증 조회와 제한시간 실행
// 이용처: 계정 연결·할당량 스냅샷의 계정 검증
// 사용방법: ClaudeCLI.authentication(home:) 호출
// 실행 예시: try ClaudeCLI().authentication(home: selectedFolder)
import CryptoKit
import Darwin
import Foundation

/// 인증정보 원문을 포함하지 않는 CLI 실패 구분
public enum ClaudeQuotaError: Error, LocalizedError, Equatable {
    case cliMissing, loginRequired, unsupportedAccount, timeout, invalidData, settingsChanged, rateLimited, liveQueryFailed, staleUsage, telemetryConflict, telemetryUnavailable
    case processFailed(Int32)
    case unrecognizedUsage

    public var errorDescription: String? {
        switch self {
        case .processFailed: return "Claude - CLI command failed"
        case .telemetryUnavailable: return "Claude - Token collector failed to start"
        case .telemetryConflict: return "Claude - OpenTelemetry settings conflict"
        case .rateLimited: return "Claude 사용량 조회가 일시적으로 제한됐습니다. 잠시 후 다시 시도해 주세요."
        case .staleUsage: return "Claude가 이전 사용량만 반환했습니다. 잠시 후 다시 조회해 주세요."
        case .liveQueryFailed: return "Claude CLI에서 /usage 조회를 완료하지 못했습니다."
        case .unrecognizedUsage: return "Claude의 /usage 응답 형식을 인식할 수 없습니다. 앱 업데이트를 확인해 주세요."
        case .cliMissing: return "Claude - Claude cli not found"
        case .loginRequired: return "Claude - Login Required"
        case .unsupportedAccount: return "Claude · claude.ai 로그인이 필요합니다."
        case .timeout: return "Claude - CLI timed out"
        case .invalidData: return "Claude - Invalid quota data"
        case .settingsChanged: return "Claude - Settings changed"
        }
    }
}

/// 계정 표시값과 비밀정보 없는 스냅샷 식별자
public struct ClaudeAuthentication: Decodable, Sendable {
    public let loggedIn: Bool
    public let authMethod: String?
    public let email: String?
    public let orgId: String?
    public let subscriptionType: String?
    public let loginExpiresAt: Date?

    private enum CodingKeys: String, CodingKey {
        case loggedIn, authMethod, email, orgId, subscriptionType, loginExpiresAt
    }

    /// 구버전 누락·잘못된 만료일을 허용하는 공식 인증 응답 복원
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        loggedIn = try values.decode(Bool.self, forKey: .loggedIn)
        authMethod = try values.decodeIfPresent(String.self, forKey: .authMethod)
        email = try values.decodeIfPresent(String.self, forKey: .email)
        orgId = try values.decodeIfPresent(String.self, forKey: .orgId)
        subscriptionType = try values.decodeIfPresent(String.self, forKey: .subscriptionType)
        if let text = try? values.decode(String.self, forKey: .loginExpiresAt) {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            loginExpiresAt = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        } else { loginExpiresAt = nil }
    }

    public var identity: String {
        let value = [email ?? "", orgId ?? "", authMethod ?? ""].joined(separator: "\n")
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public var supportsQuota: Bool {
        loggedIn && authMethod == "claude.ai"
    }
}

/// GUI 실행 환경의 PATH 누락과 Claude 설정 경로를 처리하는 실행 경계
public struct ClaudeCLI: Sendable {
    public let executable: URL?
    public let timeout: TimeInterval

    /// 실행 파일·제한시간의 테스트 주입 및 기본 CLI 탐색
    public init(executable: URL? = ClaudeCLI.locate(), timeout: TimeInterval = 5) {
        self.executable = executable
        self.timeout = timeout
    }

    /// PATH·사용자 기본 설치 경로·버전 관리자 순서의 CLI 탐색, 모두 실패 시 로그인 셸 PATH 확인
    public static func locate() -> URL? {
        locate(environment: ProcessInfo.processInfo.environment,
               homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// 탐색 입력을 주입하는 CLI 탐색, `candidatePaths` 생략 시 사용자 기본 설치 경로 사용
    static func locate(environment: [String: String], homeDirectory: URL, candidatePaths: [URL]? = nil,
                       loginShellPath: @Sendable () -> String? = CLIPathDiscovery.sharedLoginShellPath) -> URL? {
        CLIPathDiscovery.locate(
            name: "claude",
            pathEnvironment: environment["PATH"],
            candidatePaths: candidatePaths ?? [
                homeDirectory.appendingPathComponent(".local/bin/claude"),
                URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
                URL(fileURLWithPath: "/usr/local/bin/claude"),
            ],
            homeDirectory: homeDirectory,
            loginShellPath: loginShellPath
        )
    }

    /// 기본 폴더의 키체인 식별 유지 및 커스텀 설정 폴더 격리, 실행 파일 지정 시 Node 탐색 PATH 보정
    public static func environment(home: URL, inherited: [String: String] = ProcessInfo.processInfo.environment,
                                   userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
                                   executable: URL? = nil) -> [String: String] {
        var environment = inherited
        // Keep all reads and the optional Ping on the selected local login.
        for key in inherited.keys where key.hasPrefix("ANTHROPIC_") || key.hasPrefix("CLAUDE_CODE_OAUTH")
            || key.hasPrefix("CLAUDE_CODE_USE_") || key == "CLAUDE_CONFIG_DIR" || key == "CLAUDECODE" {
            environment.removeValue(forKey: key)
        }
        if let executable {
            environment["PATH"] = CLIPathDiscovery.childPath(inheritedPath: environment["PATH"], executable: executable, homeDirectory: userHome)
        }
        if home.resolvingSymlinksInPath().standardizedFileURL != userHome.appendingPathComponent(".claude").resolvingSymlinksInPath().standardizedFileURL {
            environment["CLAUDE_CONFIG_DIR"] = home.path
        }
        return environment
    }

    /// API 키 환경 우회를 제거하고 선택 설정 폴더의 로그인 상태만 조회
    public func authentication(home: URL) throws -> ClaudeAuthentication {
        try authentication(home: home, cancellation: nil)
    }

    func authentication(home: URL, cancellation: Progress?) throws -> ClaudeAuthentication {
        let data = try run(arguments: ["auth", "status"], home: home, limit: timeout, cancellation: cancellation)
        guard let authentication = try? JSONDecoder().decode(ClaudeAuthentication.self, from: data) else { throw ClaudeQuotaError.invalidData }
        guard authentication.loggedIn, authentication.email?.isEmpty == false else { throw ClaudeQuotaError.loginRequired }
        if let expiration = authentication.loginExpiresAt, expiration <= Date() { throw ClaudeQuotaError.loginRequired }
        return authentication
    }

    /// 표준입력을 닫은 CLI 명령의 크기·시간 제한 실행, 민감 출력의 로그 제외
    func run(arguments: [String], home: URL, limit: TimeInterval, cancellation: Progress? = nil,
             onLaunch: () -> Void = {}) throws -> Data {
        var cancelled: Bool { Task.isCancelled || cancellation?.isCancelled == true }
        guard let executable else { throw ClaudeQuotaError.cliMissing }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = Self.environment(home: home, executable: executable)
        let workspace = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        process.currentDirectoryURL = workspace
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = workspace.appendingPathComponent("stdout")
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
        defer { try? FileManager.default.removeItem(at: output) }
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        if cancelled { throw CancellationError() }
        try process.run()
        onLaunch()
        let group = ProcessGroupTermination.group(of: process)
        defer { ProcessGroupTermination.terminate(process, group: group, until: Date().addingTimeInterval(0.4)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(limit))
        while process.isRunning && ContinuousClock.now < deadline && !cancelled {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if cancelled { throw CancellationError() }
        if process.isRunning { throw ClaudeQuotaError.timeout }
        let size = try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber
        guard (size?.intValue ?? 0) <= 1_048_576 else { throw ClaudeQuotaError.invalidData }
        let data = try Data(contentsOf: output)
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            if arguments.starts(with: ["auth", "status"]),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["loggedIn"] as? Bool == false { throw ClaudeQuotaError.loginRequired }
            throw ClaudeQuotaError.processFailed(process.terminationStatus)
        }
        return data
    }
}
