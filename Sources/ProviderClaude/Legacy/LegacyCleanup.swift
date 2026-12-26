import Foundation

/// Only verified collector installations can be detached. Historical quota, counters,
/// session bindings and model files have no reliable ownership or migration receipt.
package struct LegacyCleanup: Sendable {
    package let home: URL
    package let statusLine: Bool
    package let telemetry: Bool
    private let originals: [String: LegacyCleanupFiles.File]
    private let replacement: Data?
    private let backup = "backup-" + UUID().uuidString

    package init?(home: URL) {
        guard let files = LegacyCleanupFiles(home) else { return nil }
        self.init(home: home, files: files)
    }

    private init?(home: URL, files: LegacyCleanupFiles) {
        guard let before = files.read("settings.json"),
              var settings = try? JSONSerialization.jsonObject(with: before.data) as? [String: Any]
        else { return nil }
        self.home = home
        var selected = ["settings.json": before]
        var createdSettings = false

        if let record = files.read("connection.json"),
           let manifest = try? JSONDecoder().decode(ClaudeStatusLineConnection.Manifest.self, from: record.data),
           let current = settings["statusLine"] as? [String: Any] {
            do {
                let old = try ClaudeStatusLineConnection.original(manifest, current: current, home: home)
                if !files.isMissing("statusline.sh") {
                    guard let script = files.read("statusline.sh"), script.modified <= record.modified,
                          ClaudeStatusLineConnection.matchesScript(script.data, home: home,
                              executable: manifest.appExecutable, oldCommand: old?["command"] as? String)
                    else { throw ClaudeQuotaError.settingsChanged }
                    selected["statusline.sh"] = script
                }
                selected["connection.json"] = record
                settings["statusLine"] = old
                createdSettings = !manifest.settingsExisted
            } catch {
                // A modified command or script is independent of the telemetry connection.
            }
        }

        if let record = files.read("telemetry-connection.json"),
           let manifest = ClaudeTelemetryConnection.decode(record.data),
           var env = settings["env"] as? [String: Any],
           manifest.installed.allSatisfy({ env[$0.key] as? String == $0.value }) {
            selected["telemetry-connection.json"] = record
            for key in manifest.installed.keys { env[key] = manifest.original[key] }
            settings["env"] = env.isEmpty && manifest.originalEnvPresent != true ? nil : env
            createdSettings = createdSettings || manifest.settingsExisted == false
        }

        statusLine = selected["connection.json"] != nil
        telemetry = selected["telemetry-connection.json"] != nil
        guard statusLine || telemetry else { return nil }
        originals = selected
        if settings.isEmpty && createdSettings {
            replacement = nil
        } else {
            guard let restored = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                  restored.count <= LegacyCleanupFiles.settingsLimit
            else { return nil }
            replacement = restored
        }
    }

    package var backupURL: URL { ClaudeQuotaSnapshot.directory(home: home).appendingPathComponent(backup) }

    package var affectedFiles: [String] {
        ["settings.json"] + originals.keys.filter { $0 != "settings.json" }.sorted().map { ".codex-quota-checker/" + $0 }
    }

    package func apply(approved: Bool) throws {
        try apply(approved: approved, beforeMove: { _ in })
    }

    func apply(approved: Bool, beforeRollback: () throws -> Void = {}, beforeMove: (String) throws -> Void) throws {
        guard approved else { return }
        guard let files = LegacyCleanupFiles(home) else { throw ClaudeQuotaError.settingsChanged }
        try files.withLock {
            guard let current = Self(home: home, files: files),
                  current.originals == originals, current.replacement == replacement else { throw ClaudeQuotaError.settingsChanged }
            try files.commit(backup: backup, originals: originals, replacement: replacement,
                             beforeRollback: beforeRollback, beforeMove: beforeMove)
        }
    }
}
