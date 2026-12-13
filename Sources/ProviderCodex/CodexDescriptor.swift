import Foundation
import QuotaCore
import QuotaInfrastructure

extension ProviderDescriptor {
    public static let codex = ProviderDescriptor(.codex, name: "Codex", folder: ".codex", environmentKey: "CODEX_HOME",
        capabilities: .init(resetCredits: true, windowAnchorPing: true, loginExpiry: false,
                            sessionActivity: .recentActivity, tokenUsage: .serverAccount,
                            serviceStatusURL: URL(string: "https://status.openai.com/")!)) { home in
        home.contains("auth.json") || home.contains("state_5.sqlite")
            || (home.contains("config.toml") && home.contains("sessions", directory: true))
            || home.name == ".codex" || home.name.hasPrefix(".codex-")
    }
}
