import Foundation
import QuotaCore

extension ClaudeAdapter: WindowAnchorCapability {
    public var windowAnchor: (any WindowAnchorCapability)? { config.isConfigured ? self : nil }

    public func ping(selection: PingModelSelection, expected: AccountSnapshot) async -> UsageWindowProbeResult {
        // The synchronous Process loop must not occupy Swift's cooperative executor.
        let cancellation = Progress(totalUnitCount: 1)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: sendPing(selection: selection, expected: expected,
                                                            cancellation: cancellation))
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    private func sendPing(selection: PingModelSelection, expected: AccountSnapshot,
                          cancellation: Progress) -> UsageWindowProbeResult {
        let started = Date()
        var executedAt: Date?
        var model = "Claude"
        func result(_ status: UsageWindowProbeResultStatus, _ category: UsageWindowProbeFailureCategory? = nil,
                    _ message: String? = nil, usage: UsageWindowProbeTokenUsage? = nil) -> UsageWindowProbeResult {
            .init(accountID: config.id, status: status, startedAt: started, completedAt: Date(),
                  usage: usage, failureCategory: category, userMessage: message,
                  commandMetadata: .init(displayName: "Claude", modelIdentifier: model, sandbox: "no-tools",
                                         isEphemeral: true, skipsGitRepositoryCheck: false, ignoresRules: true),
                  executedAt: executedAt)
        }
        guard config.isConfigured, config.provider == .claude, expected.provider == config.provider,
              expected.id == config.id, expected.connectionID == config.connectionID,
              let login = expected.verifiedLoginID, let email = expected.email, !email.isEmpty else {
            return result(.failure, .notConfigured, "Claude 계정을 다시 확인하세요.")
        }
        guard expected.hasPingBalance, let updated = expected.lastUpdated,
              abs(updated.timeIntervalSince(started)) <= 30 else {
            return result(.failure, .rateLimited, "Claude 잔량을 새로 조회하세요.")
        }
        switch selection {
        case .automatic: model = config.provider.capabilities.pingModelAliases.first ?? ""
        case .fixed(let slug): model = slug
        }
        guard config.provider.acceptsPingModel(model) else {
            model = "Claude"
            return result(.failure, .unsupportedModel, "설정에서 Claude 모델을 다시 선택하세요.")
        }
        let cli = quota.cli
        func verify() throws {
            let auth = try cli.authentication(home: config.home, cancellation: cancellation)
            guard auth.supportsQuota, auth.identity == login, auth.email == email,
                  auth.subscriptionType == expected.planType else { throw ClaudeQuotaError.loginRequired }
        }
        do {
            try verify()
            guard abs(updated.timeIntervalSinceNow) <= 30 else {
                return result(.failure, .timeout, "Claude 잔량을 새로 조회하세요.")
            }
            let data = try cli.run(arguments: [
                "--safe-mode", "--no-session-persistence", "--no-chrome", "--disable-slash-commands",
                "--tools", "", "--strict-mcp-config", "--permission-mode", "dontAsk",
                "--max-turns", "1", "--output-format", "json", "--model", model,
                "--system-prompt", "Reply with OK only.", "--print", "Reply with OK only."
            ], home: config.home, limit: 40, cancellation: cancellation, onLaunch: { executedAt = Date() })
            try verify()
            guard executedAt != nil else { return result(.failure, .launchFailure, "Claude 명령 실행 실패") }
            guard !data.isBlankPingOutput else { return result(.failure, .emptyResponse) }
            guard let reply = try? JSONDecoder().decode(PingReply.self, from: data), reply.type == "result" else {
                return result(.failure, .malformedOutput, "Claude 응답 형식 오류")
            }
            guard reply.subtype == "success", !reply.is_error else {
                return result(.failure, .commandFailure, "Claude 전송 실패")
            }
            guard reply.num_turns == 1 else { return result(.failure, .malformedOutput, "Claude 응답 형식 오류") }
            guard reply.result?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ||
                    reply.usage?.counts?.hasPositiveUsage == true else {
                return result(.failure, .emptyResponse)
            }
            return result(.success, usage: reply.usage?.counts)
        } catch is CancellationError {
            return result(.cancelled)
        } catch ClaudeQuotaError.cliMissing {
            return result(.failure, .executableUnavailable, "Claude Code CLI를 찾을 수 없습니다.")
        } catch ClaudeQuotaError.loginRequired {
            return result(.failure, .authenticationFailure, "Claude 로그인 계정이 변경되었거나 다시 로그인해야 합니다.")
        } catch ClaudeQuotaError.timeout {
            return result(.failure, .timeout, "Claude 응답 시간이 초과되었습니다.\n다음 조회에서 잔량을 확인하세요.")
        } catch {
            return result(.failure, .commandFailure, "Claude 요청을 완료하지 못했습니다.\nCLI 버전과 모델을 확인하세요.")
        }
    }

    private struct PingReply: Decodable {
        let type: String
        let subtype: String
        let is_error: Bool
        let num_turns: Int
        let result: String?
        let usage: Usage?
        struct Usage: Decodable {
            let input_tokens: Int?
            let cache_creation_input_tokens: Int?
            let cache_read_input_tokens: Int?
            let output_tokens: Int?

            var counts: UsageWindowProbeTokenUsage? {
                let inputs = [input_tokens, cache_creation_input_tokens, cache_read_input_tokens].compactMap { $0 }
                guard !inputs.isEmpty || output_tokens != nil, (output_tokens ?? 0) >= 0 else { return nil }
                var sum = 0
                for n in inputs {
                    guard n >= 0, n <= Int.max - sum else { return nil }
                    sum += n
                }
                return .init(inputTokens: inputs.isEmpty ? nil : sum, outputTokens: output_tokens)
            }
        }
    }
}
