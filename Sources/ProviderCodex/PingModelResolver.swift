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
}

public enum PingModelResolver {
    public static func isValid(_ slug: String) -> Bool {
        slug.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil
    }

    public static func resolve(_ selection: PingModelSelection, catalog: [String]) -> String? {
        let slugs = catalog.filter(isValid)
        switch selection {
        case .fixed(let slug): return slugs.first { $0 == slug }
        case .automatic:
            let candidates = slugs.filter { $0.lowercased().contains("luna") }
            func version(_ slug: String) -> [Int] {
                guard let range = slug.range(of: #"[0-9]+(\.[0-9]+)*"#, options: .regularExpression) else { return [] }
                return slug[range].split(separator: ".").compactMap { Int($0) }
            }
            return candidates.max { version($0).lexicographicallyPrecedes(version($1)) }
        }
    }
}
