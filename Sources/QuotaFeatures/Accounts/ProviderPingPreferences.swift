import QuotaCore

/// Non-Codex services keep their own opt-in. No model change may grant consent.
struct ProviderPingPreferences: Equatable {
    private var automatic = Set<String>()
    private var fixed = [String: FixedPingModel]()

    init(_ payload: AppPreferencesPayload? = nil) {
        for key in payload?.automaticPingProviders ?? [] {
            let id = ProviderID(rawValue: key)
            if id.capabilities.windowAnchorPing && !id.usesLegacyPingSettings { automatic.insert(key) }
        }
        for (key, model) in payload?.fixedModels ?? [:] {
            automatic.remove(key)
            let id = ProviderID(rawValue: key)
            guard !id.usesLegacyPingSettings, id.acceptsPingModel(model.slug) else { continue }
            fixed[key] = model
        }
    }

    var automaticProviders: [String]? { automatic.isEmpty ? nil : automatic.sorted() }
    var fixedModels: [String: FixedPingModel]? { fixed.isEmpty ? nil : fixed }

    func model(for provider: ProviderID) -> PingModelSelection {
        fixed[provider.rawValue].map { .fixed(slug: $0.slug) } ?? .automatic
    }

    func enabled(for provider: ProviderID) -> Bool {
        fixed[provider.rawValue]?.autoPing ?? automatic.contains(provider.rawValue)
    }

    mutating func update(_ selection: PingModelSelection, enabled: Bool, for provider: ProviderID) {
        let key = provider.rawValue
        switch selection {
        case .fixed(let slug):
            automatic.remove(key)
            fixed[key] = FixedPingModel(slug: slug, autoPing: enabled)
        case .automatic:
            fixed[key] = nil
            if enabled { automatic.insert(key) }
            else { automatic.remove(key) }
        }
    }
}
