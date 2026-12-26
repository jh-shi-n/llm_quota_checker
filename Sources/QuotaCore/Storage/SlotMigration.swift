import Foundation

package enum SettingsMigrator {
    package static func slots(for settings: AppPreferencesPayload, previous: [Slot],
                              choices: [String: AccountProvider] = [:],
                              validator: AccountPathValidator = .live,
                              defaultProvider: AccountProvider? = nil) -> [Slot] {
        settings.accountPaths.enumerated().map { index, path in
            let number = index + 1
            let id = "C\(number)"
            guard !path.isEmpty else { return Slot(index: number) }
            let prior = previous.first { $0.index == number }
            var connection: Connection
            if let old = prior?.connection, old.folderPath == path {
                connection = old
            } else if let choice = choices[path] {
                connection = Connection(folderPath: path, provider: choice)
            } else {
                // Keep a pending migration stable when unrelated preferences change.
                if prior?.pendingPath == path { return Slot(index: number, pendingPath: path) }
                let matches = validator.validate(path) == .valid ? ProviderRegistry.detect(URL(fileURLWithPath: path)) : []
                guard let provider = matches.count == 1 ? matches.first : (matches.isEmpty ? defaultProvider : nil)
                else { return Slot(index: number, pendingPath: path) }
                connection = Connection(folderPath: path, provider: provider)
            }
            connection.displayName = settings.accountDisplayNames?[id]
            connection.isVisible = settings.enabledAccountIDs.contains(id)
            return Slot(index: number, connection: connection)
        }
    }
}
