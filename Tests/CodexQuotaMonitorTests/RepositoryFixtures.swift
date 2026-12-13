import Foundation
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure

extension PreferencesStore {
    convenience init(userDefaults: UserDefaults = .standard, defaultPaths: [String]? = nil,
                     homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                     fileSystem: AccountPathFileSystem = .live, configurationFile: AppConfigurationFile? = nil,
                     quotaDatabaseURL: URL?) {
        self.init(userDefaults: userDefaults, defaultPaths: defaultPaths, homeDirectory: homeDirectory,
                  fileSystem: fileSystem, configurationFile: configurationFile,
                  quotaStore: quotaDatabaseURL.map(SQLiteQuotaSnapshotStore.init))
    }
}

extension AccountTokenUsageStore {
    convenience init(databaseURL: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(repository: databaseURL.map(SQLiteAccountTokenUsageStore.init), now: now)
    }
}

// Compatibility names used by the pre-migration regression fixtures.
typealias AccountState = AccountSnapshot
typealias AccountStore = AccountSnapshotStore
