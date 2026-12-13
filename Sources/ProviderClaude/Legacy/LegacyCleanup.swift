import QuotaCore
import QuotaInfrastructure
import Foundation
import Darwin

/// Only the settings action can authorize changes to an existing installation.
package struct LegacyCleanup: Equatable, Sendable {
    package let home: URL
    package let statusLine: Bool
    package let telemetry: Bool
    private let script: Bool
    private let artifacts: [String]

    package init?(home: URL) {
        self.home = home
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        let manager = FileManager.default
        func type(_ url: URL) -> FileAttributeType? {
            (try? manager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        }
        guard type(folder) == .typeDirectory, let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return nil }
        let settings = home.appendingPathComponent("settings.json")
        let canRestore = type(settings) == .typeRegular
        let scriptType = type(ClaudeStatusLineConnection.script(home: home))
        script = scriptType == .typeRegular
        statusLine = canRestore && (script || scriptType == nil)
            && type(folder.appendingPathComponent("connection.json")) == .typeRegular
            && ClaudeStatusLineConnection.canRestore(home: home)
        telemetry = canRestore && type(ClaudeTelemetryConnection.file(home: home)) == .typeRegular
            && ClaudeTelemetryConnection.isInstalled(home: home)
        artifacts = names.filter { name in
            guard type(folder.appendingPathComponent(name)) == .typeRegular else { return false }
            if ["quota.json", "official-tokens.json", "capture.lock"].contains(name) { return true }
            guard name.hasSuffix(".json"), let prefix = ["session-", "model-"].first(where: { name.hasPrefix($0) })
            else { return false }
            return UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(5))) != nil
        }.sorted()
        guard statusLine || telemetry || !artifacts.isEmpty else { return nil }
    }

    package var affectedFiles: [String] {
        var files = [String]()
        if statusLine {
            files.append("connection.json")
            if script { files.append("statusline.sh") }
        }
        if telemetry { files.append("telemetry-connection.json") }
        return (statusLine || telemetry ? ["settings.json"] : []) + (files + artifacts).map { ".codex-quota-checker/" + $0 }
    }

    package func apply(approved: Bool) throws {
        guard approved else { return }
        guard LegacyCleanup(home: home) == self else { throw ClaudeQuotaError.settingsChanged }
        if telemetry { try ClaudeTelemetryConnection.remove(home: home) }
        if statusLine { try ClaudeStatusLineConnection.remove(home: home) }
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        for name in artifacts {
            let file = folder.appendingPathComponent(name)
            guard file.withUnsafeFileSystemRepresentation({ path in path.map { unlink($0) } }) == 0 else {
                throw ClaudeQuotaError.settingsChanged
            }
        }
        // Never remove a directory recursively. A nonempty directory must survive.
        _ = folder.withUnsafeFileSystemRepresentation { path in path.map { rmdir($0) } }
    }
}
