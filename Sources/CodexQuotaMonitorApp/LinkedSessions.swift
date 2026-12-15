import Foundation
import QuotaCore
import QuotaInfrastructure
import ProviderClaude
import ProviderCodex
import ProviderAntigravity

/// Process ancestry supplies the edge only when both ends have a unique, registered session.
enum LinkedSessions {
    private typealias Endpoint = (process: SessionProcess, id: String, label: String, status: SessionActivityStatus)

    static func read(config: AccountConfig, visible: Set<String>, sources: SessionSources,
                     registered: [AccountConfig]) async -> [String: [SessionActivityAgent]] {
        guard !visible.isEmpty else { return [:] }
        let targets: [String: @Sendable (String) -> Bool]
        switch config.provider {
        case .codex: targets = ["Claude": ClaudeSessionActivityProvider.matches, "Antigravity": AntigravityAdapter.matches]
        case .claude: targets = ["Codex": CodexSessionProcess.matches]
        default: return [:]
        }
        var candidates: [Int32: [Endpoint]] = [:]
        var roots: [String: SessionProcess] = [:]
        for slot in registered where slot.isConfigured {
            guard !Task.isCancelled else { return [:] }
            let snapshot = await sources.snapshot(accountID: slot.id, home: slot.home, provider: slot.provider)
            let sessions = snapshot.sessions.filter { $0.isActive && $0.source == .cli }
            let ids = Set(sessions.map(\.id))
            guard !ids.isEmpty else { continue }
            let processes: [String: SessionProcess]
            switch slot.provider {
            case .codex: processes = CodexSessionProcess.roots(home: slot.home, visible: ids)
            case .claude: processes = ClaudeSessionActivityProvider.roots(home: slot.home, visible: ids)
            // agy exposes no unique process-to-conversation binding on the installed CLI.
            default: continue
            }
            for session in sessions {
                guard let process = processes[session.id] else { continue }
                let label = slot.provider.displayName
                let id = "\(slot.id):\(session.id)"
                candidates[process.pid, default: []].append((process, id, label, session.status))
                if slot.id == config.id && visible.contains(session.id) { roots[session.id] = process }
            }
        }
        let unique = candidates.compactMapValues { $0.count == 1 ? $0.first : nil }
        var result: [String: [SessionActivityAgent]] = [:]
        for (root, process) in roots where unique[process.pid]?.process == process {
            let agents = process.links(thread: root, targets: targets, verified: unique)
            guard !agents.isEmpty, SessionProcess.read(process.pid) == process else { continue }
            result[root] = agents
        }
        return Task.isCancelled ? [:] : result
    }
}
