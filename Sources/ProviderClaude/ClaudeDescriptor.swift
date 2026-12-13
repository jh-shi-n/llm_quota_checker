import Foundation
import QuotaCore
import QuotaInfrastructure

extension ProviderDescriptor {
    public static let claude = ProviderDescriptor(.claude, name: "Claude", folder: ".claude", environmentKey: "CLAUDE_CONFIG_DIR",
        capabilities: .init(resetCredits: false, windowAnchorPing: false, loginExpiry: true,
                            sessionActivity: .liveProcess, tokenUsage: .localFolder,
                            serviceStatusURL: URL(string: "https://status.claude.com/")!)) { home in
        home.contains(".credentials.json") || (home.contains("settings.json") && home.contains("projects", directory: true))
            || home.name == ".claude" || home.name.hasPrefix(".claude-")
    }
}
