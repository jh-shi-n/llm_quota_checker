import Foundation
package enum SettingsMigrator {
    package static func slots(for settings: AppPreferencesPayload, previous: [Slot],
                      choices: [String: AccountProvider] = [:]) -> [Slot] {
        settings.accountPaths.enumerated().map { index, path in
            let id = "C\(index + 1)"
            guard !path.isEmpty else { return Slot(index: index + 1) }
            let old = previous.first { $0.index == index + 1 }?.connection
            var connection: Connection
            if let old, old.folderPath == path {
                connection = old
            } else {
                let provider = choices[path] ?? AccountProvider.detect(home: URL(fileURLWithPath: path))
                connection = Connection(folderPath: path, provider: provider)
            }
            connection.displayName = settings.accountDisplayNames?[id]
            connection.isVisible = settings.enabledAccountIDs.contains(id)
            return Slot(index: index + 1, connection: connection)
        }
    }
}
