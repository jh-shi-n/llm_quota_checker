import Foundation
import QuotaCore
import QuotaInfrastructure

public struct AntigravityAdapter: ProviderAdapter {
    public static func executableURL() -> URL? { AntigravityCLI.executableURL() }
    package static func matches(_ executable: String) -> Bool { executable.hasSuffix("/agy") }

    public let config: AccountConfig
    typealias Run = @Sendable ([String]) throws -> Data
    typealias RunPing = @Sendable ([String], () -> Void) throws -> Data
    let run: Run
    let runPing: RunPing
    let local: AntigravityLocalData
    package var history: LocalUsageHistory?

    public init(config: AccountConfig, local: AntigravityLocalData = AntigravityLocalData()) {
        self.init(config: config, run: AntigravityCLI.run, local: local, runPing: AntigravityCLI.run(_:onLaunch:))
    }

    init(config: AccountConfig, run: @escaping Run,
         local: AntigravityLocalData = AntigravityLocalData(readTier: { nil }), runPing: RunPing? = nil) {
        self.config = config
        self.run = run
        self.runPing = runPing ?? { args, launched in
            let output = try run(args)
            launched()
            return output
        }
        self.local = local
    }

    var isCurrentHome: Bool {
        config.isConfigured && config.provider == .antigravity
            && ProviderDescriptor.antigravity.matches(AccountHomeReader(config.home))
    }

    public func fetchQuota() async -> AccountSnapshot {
        await fetchQuota(onLogin: { _ in })
    }

    /// Report the first identity while usage is pending. Only the second check authorizes a result.
    package func fetchQuota(onLogin: @escaping @Sendable (String) async -> Void) async -> AccountSnapshot {
        let worker = Task.detached(priority: .utility) { await read(onLogin: onLogin) }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        if let email = result.email, result.status == .normal, local.scope?.email == email, !Task.isCancelled {
            _ = try? await history?.observe(config, identity: email)
        } else {
            await history?.interrupt(config)
        }
        return result
    }

    private func read(onLogin: @Sendable (String) async -> Void) async -> AccountSnapshot {
        var verifiedEmail: String?
        func failure(_ status: AccountStatus, _ message: String) -> AccountSnapshot {
            AccountSnapshot(id: config.id, email: verifiedEmail, status: status, errorMessage: message, provider: config.provider)
        }
        guard isCurrentHome else {
            return failure(.notConfigured, "현재 agy 로그인을 다시 연결해 주세요.")
        }
        var generation = local.generation
        do {
            let identity = try login()
            guard let ticket = local.beginRead(identity, generation: generation) else { throw CancellationError() }
            generation = ticket
            await onLogin(identity)
            try Task.checkCancellation()
            let requestedAt = Date()
            let result = Result {
                let data = try run(["usage", "--json"])
                var snapshot = try UsageReport.snapshot(data, accountID: config.id, email: identity,
                                                        now: Date(), requestedAt: requestedAt)
                snapshot.planType = snapshot.planType ?? local.plan(for: identity, generation: generation)
                return snapshot
            }
            try Task.checkCancellation()
            guard try login() == identity else { throw AntigravityCLI.Failure.login }
            try Task.checkCancellation()
            switch result {
            case .success(let snapshot):
                guard local.verified(identity, generation: generation) else { throw CancellationError() }
                return snapshot
            case .failure(let error):
                // A verified failure can retain quota without opening a new session or token scope.
                guard local.generation == generation else { throw CancellationError() }
                verifiedEmail = identity
                throw error
            }
        } catch AntigravityCLI.Failure.missing {
            verifiedEmail = nil
            return failure(.codexNotFound, "Antigravity CLI(agy)를 찾을 수 없습니다.")
        } catch AntigravityCLI.Failure.login {
            verifiedEmail = nil
            local.signedOut(generation: generation)
            return failure(.loginRequired, "agy login으로 로그인 계정을 확인한 뒤 새로고침해 주세요.")
        } catch AntigravityCLI.Failure.timeout {
            return failure(.timeout, "Antigravity CLI 응답 시간이 초과되었습니다.")
        } catch AntigravityCLI.Failure.invalid {
            return failure(.error, "Antigravity 한도 응답 형식을 확인할 수 없습니다.")
        } catch {
            return failure(.error, "Antigravity 한도를 조회하지 못했습니다. agy usage를 확인해 주세요.")
        }
    }

    func login() throws -> String {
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

    public func sessionActivity() async -> SessionActivitySnapshot {
        await readSessions(forDetail: false)
    }

    public func sessionActivityForDetail() async -> SessionActivitySnapshot {
        await readSessions(forDetail: true)
    }

    private func readSessions(forDetail: Bool) async -> SessionActivitySnapshot {
        guard isCurrentHome, let scope = local.scope else { return .unavailable(accountID: config.id) }
        let worker = Task.detached(priority: .utility) {
            AntigravitySessions.read(home: config.home, accountID: config.id, since: scope.since, forDetail: forDetail)
        }
        let snapshot = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, scope == local.scope else { return .unavailable(accountID: config.id) }
        return snapshot
    }

    public func tokenUsage(expectedEmail: String?) async -> Result<AccountTokenUsage, CodexQuotaServiceError> {
        guard isCurrentHome, let expectedEmail, let scope = local.scope,
              scope.email == expectedEmail else { return .failure(.notConfigured) }
        let reader = local.tokens
        let worker = Task.detached(priority: .utility) { () throws -> AccountTokenUsage in
            guard try login() == expectedEmail else { throw AntigravityCLI.Failure.login }
            let attribution = try await history?.observe(config, identity: expectedEmail)
            let usage = try await reader.snapshot(home: config.home, email: expectedEmail,
                since: attribution == nil ? scope.since : .distantPast, attribution: attribution)
            try Task.checkCancellation()
            guard try login() == expectedEmail else { throw AntigravityCLI.Failure.login }
            guard local.scope == scope, local.tokens === reader else { throw CancellationError() }
            return usage
        }
        do {
            let value = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            return .success(value)
        } catch AntigravityCLI.Failure.login {
            await history?.interrupt(config)
            local.signedOut(matching: expectedEmail)
            return .failure(.cancelled)
        } catch {
            await history?.interrupt(config)
            if error is CancellationError { return .failure(.cancelled) }
            return .failure(.protocolError("Gemini 로컬 토큰 기록을 확인하지 못했습니다."))
        }
    }
}

enum AntigravityCLI {
    enum Failure: Error { case missing, login, timeout, invalid, command }

    static func executableURL() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        return CLIPathDiscovery.locate(name: "agy", pathEnvironment: env["PATH"],
            candidatePaths: [home.appendingPathComponent(".local/bin/agy"),
                URL(fileURLWithPath: "/opt/homebrew/bin/agy"), URL(fileURLWithPath: "/usr/local/bin/agy")],
            homeDirectory: home)
    }

    static func process(_ arguments: [String], workspace: URL) throws -> Process {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        guard let executable = executableURL() else { throw Failure.missing }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workspace
        var environment = env.filter { ["PATH", "TMPDIR", "USER", "LOGNAME", "LANG", "HTTPS_PROXY", "NO_PROXY",
                                        "HTTP_PROXY", "http_proxy", "https_proxy", "no_proxy"].contains($0.key) }
        environment["HOME"] = home.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    static func run(_ arguments: [String]) throws -> Data {
        try run(arguments, onLaunch: {})
    }

    static func run(_ arguments: [String], onLaunch: () -> Void) throws -> Data {
        let workspace = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let process = try process(arguments, workspace: workspace)
        let pipe = Pipe()
        process.standardOutput = pipe
        let handle = pipe.fileHandleForReading
        defer { try? handle.close() }
        try Task.checkCancellation()
        try process.run()
        onLaunch()
        let group = ProcessGroupTermination.group(of: process)
        defer { ProcessGroupTermination.terminate(process, group: group, until: Date().addingTimeInterval(0.4)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(arguments.contains("--print") ? 50 : 12))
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
