import Darwin
import Foundation
import QuotaCore

/// Older installers restore only the app. Keep their settings and defaults live until
/// the installer acknowledges the ready signal from this particular launch.
@MainActor
package final class UpdateSettingsTransaction: SettingsRepository {
    private static let maximumSettingsSize = 16 * 1024 * 1024
    private let live: AppConfigurationFile
    private let candidate: AppConfigurationFile
    private let defaults: UserDefaults
    private let nonce: String
    private let state: URL
    private var original: Original?
    private var prepared: AppConfigurationDocument?
    private var preparedBytes: Data?
    private var committing = false
    package private(set) var isStagingUpdate = true

    private struct Original: Equatable {
        let config: Data?
        let installation: Data?
        let bundle: Data?
        let preferences: NSDictionary
    }

    package init(live: AppConfigurationFile, nonce: String, state: URL? = nil,
                 defaults: UserDefaults = .standard) {
        self.live = live
        self.nonce = nonce
        let state = state ?? AppUpdateState.directory
        self.state = state
        self.defaults = defaults
        let name = "settings-" + (UUID(uuidString: nonce)?.uuidString ?? "invalid") + "-" + UUID().uuidString
        candidate = AppConfigurationFile(fileURL: state.appendingPathComponent(name).appendingPathComponent("candidate.json"))
    }

    package var exists: Bool { live.exists }
    var backupFolder: URL { candidate.fileURL.deletingLastPathComponent() }

    private func snapshot() throws -> Original {
        func bytes(_ url: URL) throws -> Data? {
            try AppUpdateState.readRegularFile(url, limit: Self.maximumSettingsSize)
        }
        let config = try bytes(live.fileURL)
        let legacy = live.fileURL.deletingLastPathComponent().appendingPathComponent("installation.json")
        var preferences: [String: Any] = [:]
        for key in PreferenceKeys.legacySettings { preferences[key] = defaults.object(forKey: key) }
        return try Original(config: config, installation: config == nil ? bytes(legacy) : nil,
                            bundle: defaults.data(forKey: PreferenceKeys.settingsBundle),
                            preferences: preferences as NSDictionary)
    }

    package func read() throws -> AppConfigurationDocument? {
        guard isStagingUpdate else { return try live.read() }
        guard UUID(uuidString: nonce) != nil else { throw AppUpdateInstallError.invalidApp }
        if original == nil {
            let source = try snapshot()
            try FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let settings = source.preferences.count > 0
                ? try PropertyListSerialization.data(fromPropertyList: source.preferences, format: .binary, options: 0) : nil
            for (name, contents) in [("config.json", source.config), ("installation.json", source.installation),
                                     ("defaults.plist", settings),
                                     ("preferences.data", source.bundle)] {
                guard let contents else { continue }
                let backup = backupFolder.appendingPathComponent(name)
                try contents.write(to: backup, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                guard try Data(contentsOf: backup) == contents else { throw CocoaError(.fileWriteUnknown) }
            }
            original = source
        }
        return try live.read()
    }

    package func saveV3(settings: AppPreferencesPayload, history: InstallationHistory, removed: Bool, slots: [Slot]) throws {
        guard isStagingUpdate else {
            try live.saveV3(settings: settings, history: history, removed: removed, slots: slots)
            return
        }
        guard let original, try snapshot() == original else { throw CocoaError(.fileWriteUnknown) }
        try candidate.saveV3(settings: settings, history: history, removed: removed, slots: slots)
        prepared = try candidate.read()
        preparedBytes = try AppUpdateState.readRegularFile(candidate.fileURL, limit: Self.maximumSettingsSize)
        guard prepared?.slots == slots, prepared?.accountPathsWereRemoved == removed else { throw CocoaError(.fileReadCorruptFile) }
        try validate()
    }

    package func validate() throws {
        guard isStagingUpdate, let original, try snapshot() == original,
              let prepared, prepared.schemaVersion == 3, prepared.settings != nil, prepared.installation != nil,
              let preparedBytes, try AppUpdateState.readRegularFile(candidate.fileURL, limit: Self.maximumSettingsSize) == preparedBytes,
              prepared.slots?.count == SlotLayout.capacity, try candidate.read() == prepared
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    package func commitAfterInstallation(version: String, attempts: Int = 300) async throws {
        guard !committing, attempts > 0 else { throw AppUpdateInstallError.invalidApp }
        committing = true
        defer { committing = false }
        for _ in 0..<attempts {
            try Task.checkCancellation()
            if try AppUpdateState.confirmed(nonce: nonce, version: version, directory: state) {
                try validate()
                guard let prepared, let original, let preparedBytes else { throw CocoaError(.fileReadCorruptFile) }
                let changed = try live.prepareForUpdate(prepared)
                try validate()
                if changed {
                    try Self.publish(candidate: candidate.fileURL, to: live.fileURL,
                                     expected: original.config, replacement: preparedBytes)
                }
                isStagingUpdate = false
                self.original = nil
                self.prepared = nil
                self.preparedBytes = nil
                // Keep original settings for recovery. Discard only this launch's temporary files.
                for file in [candidate.fileURL, candidate.fileURL.deletingPathExtension().appendingPathExtension("precision.json")] {
                    _ = unlink(file.path)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AppUpdateInstallError.invalidApp
    }

    /// Exchange rather than overwrite. If another writer won the race, put its file back.
    static func publish(candidate: URL, to destination: URL, expected: Data?, replacement: Data) throws {
        guard try AppUpdateState.readRegularFile(candidate, limit: replacement.count) == replacement else {
            throw CocoaError(.fileWriteUnknown)
        }
        let flags = UInt32(expected == nil ? RENAME_EXCL : RENAME_SWAP)
        guard renamex_np(candidate.path, destination.path, flags) == 0 else { throw CocoaError(.fileWriteUnknown) }
        do {
            if let expected {
                guard try AppUpdateState.readRegularFile(candidate, limit: expected.count) == expected else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            guard try AppUpdateState.readRegularFile(destination, limit: replacement.count) == replacement else {
                throw CocoaError(.fileWriteUnknown)
            }
        } catch {
            // Never displace a second writer. The first displaced file remains in the private attempt folder.
            if (try? AppUpdateState.readRegularFile(destination, limit: replacement.count)) == replacement {
                _ = renamex_np(destination.path, candidate.path, flags)
            }
            throw error
        }
    }
}
