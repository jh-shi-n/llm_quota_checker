import Foundation
import QuotaCore
import QuotaInfrastructure
import ProviderClaude
import ProviderCodex
import ProviderAntigravity

/// UI-only overlay. The completion monitor still sees the original provider snapshot.
enum LinkedSessions {
    static func read(config: AccountConfig, visible: Set<String>) async -> [String: [SessionActivityAgent]] {
        guard !visible.isEmpty else { return [:] }
        let worker = Task.detached(priority: .utility) { () -> [String: [SessionActivityAgent]] in
            let roots: [String: SessionProcess]
            let targets: [String: @Sendable (String) -> Bool]
            switch config.provider {
            case .codex:
                roots = CodexSessionProcess.roots(home: config.home, visible: visible)
                targets = ["Claude": ClaudeSessionActivityProvider.matches, "Antigravity": AntigravityAdapter.matches]
            case .claude:
                roots = ClaudeSessionActivityProvider.roots(home: config.home, visible: visible)
                targets = ["Codex": CodexSessionProcess.matches]
            default: return [:]
            }
            var result: [String: [SessionActivityAgent]] = [:]
            for (id, process) in roots {
                let agents = process.links(thread: id, targets: targets)
                guard !agents.isEmpty, SessionProcess.read(process.pid) == process else { continue }
                result[id] = agents
            }
            return result
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
