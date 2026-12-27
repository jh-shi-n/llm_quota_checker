import Foundation

public enum PingModelSelection: Codable, Equatable, Sendable {
    case automatic
    case fixed(slug: String)

    public var identifier: String {
        switch self {
        case .automatic: "auto-luna"
        case .fixed(let slug): slug
        }
    }

    public init(identifier: String) {
        self = identifier == "auto-luna" || identifier.isEmpty ? .automatic : .fixed(slug: identifier)
    }

    public static func isValid(_ slug: String) -> Bool {
        slug.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#, options: .regularExpression) != nil
    }
}

/// A fixed model carries its own opt-in. Older versions cannot safely infer that opt-in.
public struct FixedPingModel: Codable, Equatable, Sendable {
    public let slug: String
    public let autoPing: Bool

    public init(slug: String, autoPing: Bool) {
        self.slug = slug
        self.autoPing = autoPing
    }
}

extension ProviderID {
    /// Only Codex owns the original v3 pingModel and autoPing keys.
    package var usesLegacyPingSettings: Bool { self == .codex }

    public func acceptsPingModel(_ slug: String) -> Bool {
        guard let descriptor, descriptor.capabilities.windowAnchorPing,
              slug != PingModelSelection.automatic.identifier, PingModelSelection.isValid(slug) else { return false }
        let aliases = descriptor.capabilities.pingModelAliases
        return aliases.isEmpty ? descriptor.acceptsModel(slug) : aliases.contains(slug)
    }
}
