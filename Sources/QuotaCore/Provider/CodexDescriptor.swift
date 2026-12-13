import Foundation

extension ProviderDescriptor {
    public static let codex = ProviderDescriptor(.codex, name: "Codex", folder: ".codex", environmentKey: "CODEX_HOME",
        capabilities: .init(resetCredits: true, windowAnchorPing: true, loginExpiry: false,
                            sessionActivity: .recentActivity, tokenUsage: .serverAccount,
                            serviceStatusURL: URL(string: "https://status.openai.com/"),
                            serviceName: "OpenAI", groupsStatusByProduct: true, usageRestrictions: true), plan: CodexPlanCatalog.lookup) { home in
        home.contains("auth.json") || home.contains("state_5.sqlite")
            || (home.contains("config.toml") && home.contains("sessions", directory: true))
            || home.matchesFolder(".codex")
    }
}

enum CodexPlanCatalog {
    static func lookup(_ code: String) -> (String, PlanTier.Rank)? {
        switch code {
        case "free": ("무료", .free)
        case "pro", "prolite", "promax": ("프로", .pro)
        case "team", "business": ("비즈니스", .pro)
        case "enterprise": ("엔터프라이즈", .enterprise)
        case "edu": ("교육", .plus)
        case "go": ("Go", .go)
        case "plus": ("플러스", .plus)
        case "self_serve_business_prolite", "self_serve_business_usage_based": ("비즈니스", .pro)
        case "ent26": ("엔터프라이즈", .enterprise)
        case "enterprise_cbp_automation": ("엔터프라이즈 자동화", .enterprise)
        case "enterprise_cbp_usage_based": ("엔터프라이즈 사용량 기반", .enterprise)
        case "edu_plus": ("교육 플러스", .plus)
        case "edu_pro": ("교육 프로", .pro)
        default: nil
        }
    }
}
