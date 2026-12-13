import Foundation

/// Only the settings action can authorize changes to an existing installation.
struct LegacyCleanup: Equatable {
    let home: URL
    let statusLine: Bool
    let telemetry: Bool
    let quota: Bool

    init?(home: URL) {
        self.home = home
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return nil }
        statusLine = ClaudeStatusLineConnection.isInstalled(home: home)
        telemetry = ClaudeTelemetryConnection.isInstalled(home: home)
        quota = (try? ClaudeQuotaSnapshot.read(home: home)) != nil
        guard statusLine || telemetry || quota else { return nil }
        for file in affectedFiles {
            let path = home.appendingPathComponent(file)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        }
    }

    var affectedFiles: [String] {
        var files: [String] = []
        if statusLine { files += ["connection.json", "statusline.sh"] }
        if telemetry { files.append("telemetry-connection.json") }
        if quota { files.append("quota.json") }
        return (statusLine || telemetry ? ["settings.json"] : []) + files.map { ".codex-quota-checker/" + $0 }
    }

    func apply(approved: Bool) throws {
        guard approved else { return }
        guard LegacyCleanup(home: home) == self else { throw ClaudeQuotaError.settingsChanged }
        if telemetry { try ClaudeTelemetryConnection.remove(home: home) }
        if statusLine { try ClaudeStatusLineConnection.remove(home: home) }
        if quota { try FileManager.default.removeItem(at: ClaudeQuotaSnapshot.file(home: home)) }
    }
}
