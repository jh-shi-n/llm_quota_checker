import Foundation
import ProviderClaude
import ProviderCodex
import QuotaCore
import QuotaInfrastructure

public typealias AccountProvider = ProviderID

public enum ProviderRegistry {
    public static let providers: [ProviderDescriptor] = [.codex, .claude]

    public static func detect(_ folder: URL, fileManager: FileManager = .default) -> [AccountProvider] {
        let reader = AccountHomeReader(folder, fileManager: fileManager)
        return providers.filter { $0.matches(reader) }.map(\.id)
    }

    public static func suggestions(home: URL, environment: [String: String], excluding paths: [String]) -> [String] {
        func expanded(_ path: String) -> String {
            path.hasPrefix("~/") ? home.appendingPathComponent(String(path.dropFirst(2))).path : path
        }
        var seen = Set(paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: expanded($0)).resolvingSymlinksInPath().path })
        return providers.flatMap { [home.appendingPathComponent($0.defaultFolder).path, environment[$0.environmentKey]] }
            .compactMap { $0 }.map(expanded).filter { $0.hasPrefix("/") && seen.insert(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path).inserted }
    }
}

extension AccountProvider {
    var descriptor: ProviderDescriptor? {
        ProviderRegistry.providers.first { $0.id == self }
    }

    public var displayName: String { descriptor?.displayName ?? rawValue }
    public var capabilities: ProviderCapabilities {
        descriptor?.capabilities ?? .init(resetCredits: false, windowAnchorPing: false, loginExpiry: false,
                                          sessionActivity: nil, tokenUsage: nil, serviceStatusURL: nil)
    }

    /// Legacy configs may refer to offline folders. New connections require a unique match or explicit choice.
    public static func detect(home: URL, fileManager: FileManager = .default) -> Self {
        ProviderRegistry.detect(home, fileManager: fileManager).first ?? .codex
    }
}
