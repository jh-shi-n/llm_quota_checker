import Foundation
import QuotaCore

public struct AccountHomeReader {
    private let originalName: String
    private let home: URL
    private let fileManager: FileManager

    public init(_ home: URL, fileManager: FileManager = .default) {
        self.originalName = home.lastPathComponent.lowercased()
        self.home = home.resolvingSymlinksInPath()
        self.fileManager = fileManager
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
    public let matches: @Sendable (AccountHomeReader) -> Bool

    public init(_ id: ProviderID, name: String, folder: String, environmentKey: String,
                capabilities: ProviderCapabilities, matches: @escaping @Sendable (AccountHomeReader) -> Bool) {
        self.id = id
        self.displayName = name
        self.defaultFolder = folder
        self.environmentKey = environmentKey
        self.capabilities = capabilities
        self.matches = matches
    }
}

public enum AppPaths {
    // Preserve the existing shared database and its WAL during the v3 settings migration.
    public static var defaultDatabaseURL: URL {
        let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return supportDirectory
            .appendingPathComponent("CodexQuotaMonitor", isDirectory: true)
            .appendingPathComponent("token-usage.sqlite", isDirectory: false)
            .standardizedFileURL
    }

    public static func temporaryWorkspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("codex-quota-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }
}
