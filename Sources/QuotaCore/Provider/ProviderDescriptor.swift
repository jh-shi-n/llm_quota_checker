import Foundation
public struct AccountHomeReader {
    private let originalName: String
    private let home: URL
    private let fileManager: FileManager

    public init(_ home: URL, fileManager: FileManager = .default) {
        self.originalName = home.lastPathComponent.lowercased()
        self.home = home.resolvingSymlinksInPath()
        self.fileManager = fileManager
    }

    public func isCurrentHome(_ component: String) -> Bool {
        home.standardizedFileURL.path == fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(component).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public func matchesFolder(_ name: String) -> Bool {
        [originalName, home.lastPathComponent.lowercased()].contains { $0 == name || $0.hasPrefix(name + "-") }
    }

    public func contains(_ component: String, directory: Bool = false) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: home.appendingPathComponent(component).path, isDirectory: &isDirectory)
            && isDirectory.boolValue == directory
    }
}

public struct ProviderDescriptor: Sendable {
    public let id: ProviderID
    public let displayName: String
    public let defaultFolder: String
    public let environmentKey: String
    public let capabilities: ProviderCapabilities
    public let plan: @Sendable (String) -> (String, PlanTier.Rank)?
    public let acceptsModel: @Sendable (String) -> Bool
    public let matches: @Sendable (AccountHomeReader) -> Bool

    public init(_ id: ProviderID, name: String, folder: String, environmentKey: String,
                capabilities: ProviderCapabilities,
                plan: @escaping @Sendable (String) -> (String, PlanTier.Rank)? = { _ in nil },
                acceptsModel: @escaping @Sendable (String) -> Bool = { _ in true },
                matches: @escaping @Sendable (AccountHomeReader) -> Bool) {
        self.id = id
        self.displayName = name
        self.defaultFolder = folder
        self.environmentKey = environmentKey
        self.capabilities = capabilities
        self.plan = plan
        self.acceptsModel = acceptsModel
        self.matches = matches
    }
}
