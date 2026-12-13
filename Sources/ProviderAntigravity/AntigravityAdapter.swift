import Foundation
import QuotaCore
import QuotaInfrastructure

public struct AntigravityAdapter: ProviderAdapter {
    package static func matches(_ executable: String) -> Bool { executable.hasSuffix("/agy") }

    public let config: AccountConfig
    typealias Run = @Sendable ([String]) throws -> Data
    private let run: Run

    public init(config: AccountConfig) {
        self.init(config: config, run: AntigravityCLI.run)
    }

    init(config: AccountConfig, run: @escaping Run) {
        self.config = config
        self.run = run
    }

    public func fetchQuota() async -> AccountSnapshot {
        let worker = Task.detached(priority: .utility) { read() }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private func read() -> AccountSnapshot {
        func failure(_ status: AccountStatus, _ message: String) -> AccountSnapshot {
            AccountSnapshot(id: config.id, status: status, errorMessage: message, provider: config.provider)
        }
        guard config.isConfigured, config.provider == .antigravity,
              ProviderDescriptor.antigravity.matches(AccountHomeReader(config.home)) else {
            return failure(.notConfigured, "현재 agy 로그인을 다시 연결해 주세요.")
        }
        do {
            let identity = try login()
            let data = try run(["usage", "--json"])
            guard try login() == identity else { throw AntigravityCLI.Failure.login }
            return try UsageReport.snapshot(data, accountID: config.id, email: identity, now: Date())
        } catch AntigravityCLI.Failure.missing {
            return failure(.codexNotFound, "Antigravity CLI(agy)를 찾을 수 없습니다.")
        } catch AntigravityCLI.Failure.login {
            return failure(.loginRequired, "agy login으로 로그인 계정을 확인한 뒤 새로고침해 주세요.")
        } catch AntigravityCLI.Failure.timeout {
            return failure(.timeout, "Antigravity CLI 응답 시간이 초과되었습니다.")
        } catch AntigravityCLI.Failure.invalid {
            return failure(.error, "Antigravity 한도 응답 형식을 확인할 수 없습니다.")
        } catch {
            return failure(.error, "Antigravity 한도를 조회하지 못했습니다. agy usage를 확인해 주세요.")
        }
    }

    private func login() throws -> String {
        let data = try run(["login", "--status"])
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Signed in as "
        guard text.hasPrefix(prefix),
              let email = text.dropFirst(prefix.count).split(whereSeparator: \.isWhitespace).first,
              email.count <= 254, email.filter({ $0 == "@" }).count == 1, email.first != "@", email.last != "@",
              email.allSatisfy({ $0.isLetter || $0.isNumber || "._+-@".contains($0) }) else {
            throw AntigravityCLI.Failure.login
        }
        return email.lowercased()
    }

    public func sessionActivity() async -> SessionActivitySnapshot { .unavailable(accountID: config.id) }
    public func tokenUsage(expectedEmail: String?) async -> Result<AccountTokenUsage, CodexQuotaServiceError> {
        .failure(.notConfigured)
    }
}

enum AntigravityCLI {
    enum Failure: Error { case missing, login, timeout, invalid, command }

    static func run(_ arguments: [String]) throws -> Data {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        guard let executable = CLIPathDiscovery.locate(name: "agy", pathEnvironment: env["PATH"],
            candidatePaths: [home.appendingPathComponent(".local/bin/agy"),
                URL(fileURLWithPath: "/opt/homebrew/bin/agy"), URL(fileURLWithPath: "/usr/local/bin/agy")],
            homeDirectory: home) else { throw Failure.missing }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let workspace = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        process.currentDirectoryURL = workspace
        var environment = env.filter { ["PATH", "TMPDIR", "USER", "LOGNAME", "LANG", "HTTPS_PROXY", "NO_PROXY",
                                        "HTTP_PROXY", "http_proxy", "https_proxy", "no_proxy"].contains($0.key) }
        environment["HOME"] = home.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let handle = pipe.fileHandleForReading
        defer { try? handle.close() }
        try Task.checkCancellation()
        try process.run()
        let group = ProcessGroupTermination.group(of: process)
        defer { ProcessGroupTermination.terminate(process, group: group, until: Date().addingTimeInterval(0.4)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        let limit = 1_048_576
        var data = Data()
        repeat {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let running = process.isRunning
            let previousCount = data.count
            ProcessGroupTermination.drain(handle, limit: limit + 1 - data.count) { data.append($0) }
            guard data.count <= limit else { throw Failure.invalid }
            if data.count == previousCount {
                if !running { break }
                Thread.sleep(forTimeInterval: 0.02)
            }
        } while true
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw arguments.first == "login" ? Failure.login : Failure.command
        }
        return data
    }
}
