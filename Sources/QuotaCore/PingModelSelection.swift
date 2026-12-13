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
        slug.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil
    }
}
