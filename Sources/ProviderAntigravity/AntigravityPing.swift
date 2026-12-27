import Foundation
import QuotaCore

extension AntigravityAdapter: WindowAnchorCapability {
    public var windowAnchor: (any WindowAnchorCapability)? { isCurrentHome ? self : nil }

    public static func modelSlugs() async -> [String] {
        let work = Task.detached(priority: .utility) {
            try availableModels(AntigravityCLI.run(["models"]))
        }
        return await withTaskCancellationHandler { (try? await work.value) ?? [] } onCancel: { work.cancel() }
    }

    public func ping(selection: PingModelSelection, expected: AccountSnapshot) async -> UsageWindowProbeResult {
        let worker = Task.detached(priority: .utility) { sendPing(selection: selection, expected: expected) }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private func sendPing(selection: PingModelSelection, expected: AccountSnapshot) -> UsageWindowProbeResult {
        let started = Date()
        var executedAt: Date?
        var model = "Gemini"
        func result(_ status: UsageWindowProbeResultStatus, _ failure: UsageWindowProbeFailureCategory? = nil,
                    _ message: String? = nil, usage: UsageWindowProbeTokenUsage? = nil) -> UsageWindowProbeResult {
            UsageWindowProbeResult(accountID: config.id, status: status, startedAt: started, completedAt: Date(),
                usage: usage, failureCategory: failure, userMessage: message,
                commandMetadata: .init(displayName: "Gemini", modelIdentifier: model, sandbox: "terminal",
                                       isEphemeral: false, skipsGitRepositoryCheck: false, ignoresRules: false),
                executedAt: executedAt)
        }
        guard isCurrentHome, expected.provider == config.provider, expected.id == config.id,
              config.connectionID == expected.connectionID, expected.status == .normal,
              let email = expected.email, !email.isEmpty else {
            return result(.failure, .notConfigured, "Gemini 로그인을 먼저 확인해 주세요.")
        }
        guard expected.hasPingBalance, let updated = expected.lastUpdated,
              abs(updated.timeIntervalSince(started)) <= 30 else {
            return result(.failure, .rateLimited, "Gemini 잔량을 새로 조회하세요.")
        }
        do {
            try Task.checkCancellation()
            guard let selected = Self.pingModel(try run(["models"]), selection: selection) else {
                return result(.failure, .modelUnavailable, "사용할 Gemini 모델을 찾지 못했습니다.\n할당량 설정에서 모델 목록을 새로고침하세요.")
            }
            model = selected
            guard try login() == email else { throw AntigravityCLI.Failure.login }
            try Task.checkCancellation()
            guard abs(updated.timeIntervalSinceNow) <= 30 else {
                return result(.failure, .timeout, "Gemini 잔량을 새로 조회하세요.")
            }
            let data = try runPing(["--no-server", "--sandbox", "--disable-slash-commands", "--model", selected,
                                "--output-format", "json", "--print-timeout", "40s", "--print",
                                "Reply with OK only. Do not use tools."]) { executedAt = Date() }
            try Task.checkCancellation()
            guard try login() == email else { throw AntigravityCLI.Failure.login }
            guard executedAt != nil else { return result(.failure, .launchFailure, "Gemini 명령 실행 실패") }
            guard !data.isBlankPingOutput else { return result(.failure, .emptyResponse) }
            guard let response = try? JSONDecoder().decode(PingResponse.self, from: data) else {
                return result(.failure, .malformedOutput, "Gemini 응답 형식 오류")
            }
            guard response.status == "SUCCESS" else { return result(.failure, .commandFailure, "Gemini 전송 실패") }
            guard response.num_turns > 0 else { return result(.failure, .malformedOutput, "Gemini 응답 형식 오류") }
            guard response.response?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ||
                    response.usage?.counts?.hasPositiveUsage == true else {
                return result(.failure, .emptyResponse)
            }
            return result(.success, usage: response.usage?.counts)
        } catch is CancellationError {
            return result(.cancelled)
        } catch AntigravityCLI.Failure.login {
            local.signedOut(matching: email)
            return result(.failure, .authenticationFailure, "Gemini 로그인 계정이 변경되었거나 로그인이 필요합니다.")
        } catch AntigravityCLI.Failure.missing {
            return result(.failure, .executableUnavailable, "Antigravity CLI(agy)를 찾을 수 없습니다.")
        } catch AntigravityCLI.Failure.timeout {
            return result(.failure, .timeout, "Gemini 응답 시간이 초과되었습니다. 다음 조회에서 잔량을 확인해 주세요.")
        } catch {
            return result(.failure, .commandFailure, "Gemini 요청을 완료하지 못했습니다. agy 로그인과 모델을 확인해 주세요.")
        }
    }

    static func availableModels(_ data: Data) -> [String] {
        var seen = Set<String>()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) }
            .filter { ProviderID.antigravity.acceptsPingModel($0) && seen.insert($0).inserted }
    }

    static func pingModel(_ data: Data, selection: PingModelSelection = .automatic) -> String? {
        let slugs = availableModels(data)
        if case .fixed(let slug) = selection { return slugs.first { $0 == slug } }
        return slugs.first { $0.contains("flash-lite") && !$0.hasSuffix("-high") }
            ?? slugs.first { $0.contains("flash") && ($0.hasSuffix("-low") || $0.hasSuffix("-flash")) }
            ?? slugs.first { $0.hasSuffix("-hydrogen-low") }
            ?? slugs.first { $0.hasSuffix("-low") }
    }

    private struct PingResponse: Decodable {
        let status: String
        let num_turns: Int
        let response: String?
        let usage: Usage?
        struct Usage: Decodable {
            let input_tokens: Int?
            let output_tokens: Int?
            let total_tokens: Int?
            var counts: UsageWindowProbeTokenUsage? {
                guard [input_tokens, output_tokens, total_tokens].compactMap({ $0 }).allSatisfy({ $0 >= 0 }) else { return nil }
                return UsageWindowProbeTokenUsage(inputTokens: input_tokens, outputTokens: output_tokens, totalTokens: total_tokens)
            }
        }
    }
}
