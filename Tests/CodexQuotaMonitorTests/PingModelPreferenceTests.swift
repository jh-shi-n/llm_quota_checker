import Foundation
import XCTest
@testable import QuotaCore
@testable import QuotaFeatures
@testable import QuotaInfrastructure
@testable import ProviderCodex

@MainActor
final class PingModelPreferenceTests: XCTestCase {

    func testClaudeOptInAliasesAndSaveFailureAreIsolated() async throws {
        let suite = "Claude.Settings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let file = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        func load() -> PreferencesStore { PreferencesStore(userDefaults: defaults, configurationFile: file) }
        let preferences = load()
        preferences.updateAutomaticResetPing(true, for: .codex)
        preferences.updateAutomaticResetPing(true, for: .antigravity)
        XCTAssertFalse(preferences.automaticPingEnabled(for: .claude))
        XCTAssertEqual(ProviderID.claude.capabilities.pingModelAliases, ["haiku", "sonnet", "opus"])
        for bad in ["gpt-example", "gemini-sample", "--foo", "opus\n", "auto-luna"] {
            XCTAssertFalse(preferences.updatePingModel(.fixed(slug: bad), for: .claude))
        }
        XCTAssertTrue(preferences.updatePingModel(.fixed(slug: "sonnet"), for: .claude))
        XCTAssertFalse(load().automaticPingEnabled(for: .claude))
        preferences.updateAutomaticResetPing(true, for: .claude)
        let again = load()
        XCTAssertTrue(again.automaticPingEnabled(for: .claude))
        XCTAssertEqual(again.pingModel(for: .claude), .fixed(slug: "sonnet"))
        XCTAssertEqual(try file.read()?.settings?.automaticPingProviders, ["antigravity"])
        XCTAssertTrue(again.updatePingModel(.automatic, for: .claude))
        XCTAssertEqual(try file.read()?.settings?.automaticPingProviders, ["antigravity", "claude"])
        try Data("invalid".utf8).write(to: file.fileURL)
        again.updateAutomaticResetPing(false, for: .claude)
        XCTAssertNotNil(again.persistenceError)
        XCTAssertTrue(again.automaticPingEnabled(for: .claude))
        XCTAssertTrue(again.automaticPingEnabled(for: .codex))
        XCTAssertTrue(again.automaticPingEnabled(for: .antigravity))
    }

    func testProtectedModelRoundTripAndRollback() async throws {
        let suite = "ModelTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let file = AppConfigurationFile(fileURL: root.appendingPathComponent("config.json"))
        func store() -> PreferencesStore { PreferencesStore(userDefaults: defaults, configurationFile: file) }
        let first = store()
        first.updatePingModel("gpt-6-luna")
        first.updateAutomaticResetPing(true)
        first.updateAutomaticResetPing(true, for: .antigravity)
        first.updateQuotaDecimalPlaces(2, for: "C1")
        XCTAssertEqual(try file.read()?.settings?.automaticPingProviders, ["antigravity"])
        let choice = PingModelSelection.fixed(slug: "gemini-4-neon-high")
        XCTAssertTrue(first.updatePingModel(choice, for: .antigravity))
        let bytes = try Data(contentsOf: file.fileURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let reset = try XCTUnwrap(json["resetTime"] as? [String: Any])
        XCTAssertEqual(json["schemaVersion"] as? Int, 3)
        XCTAssertNil(reset["automaticPingProviders"])
        XCTAssertNotNil(reset["fixedModels"])
        XCTAssertEqual(reset["autoPing"] as? Bool, true)
        let next = store()
        XCTAssertEqual(next.pingModel(for: .antigravity), choice)
        XCTAssertEqual(next.pingModel(for: .codex), .fixed(slug: "gpt-6-luna"))
        XCTAssertTrue(next.automaticPingEnabled(for: .antigravity))
        XCTAssertEqual(next.quotaDecimalPlaces["C1"], 2)
        XCTAssertEqual(first.slots, next.slots)
        var changes = 0
        next.onAutomaticResetPingChanged = { _ in changes += 1 }
        try Data("invalid".utf8).write(to: file.fileURL)
        XCTAssertFalse(next.updatePingModel(.automatic, for: .antigravity))
        next.updateAutomaticResetPing(false, for: .antigravity)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(next.pingModel(for: .antigravity), choice)
        XCTAssertTrue(next.automaticPingEnabled(for: .antigravity))
        try bytes.write(to: file.fileURL)
        next.updateAutomaticResetPing(false, for: .antigravity)
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(store().automaticPingEnabled(for: .antigravity))
        XCTAssertTrue(next.updatePingModel(.automatic, for: .antigravity))
        XCTAssertNil(try file.read()?.settings?.fixedModels)
        XCTAssertFalse(next.automaticPingEnabled(for: .antigravity))
        next.updateAutomaticResetPing(true, for: .antigravity)
        XCTAssertTrue(next.updatePingModel(choice, for: .antigravity))
        XCTAssertTrue(next.updatePingModel(.automatic, for: .antigravity))
        XCTAssertEqual(try file.read()?.settings?.automaticPingProviders, ["antigravity"])
    }

    func testDefaultsIsolationAndRestrictedSlugs() async throws {
        let suite = "ModelTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PreferencesStore(userDefaults: defaults)
        for slug in ["auto-luna", "gemini-x\n", "gemini-x y", "gpt-x", "gemini-x-orchestrator", "gemini-" + String(repeating: "x", count: 122)] {
            XCTAssertFalse(first.updatePingModel(.fixed(slug: slug), for: .antigravity))
        }
        XCTAssertFalse(first.updatePingModel(.fixed(slug: "gemini-sample"), for: .claude))
        XCTAssertTrue(first.updatePingModel(.fixed(slug: "gemini-sample"), for: .antigravity))
        let other = PreferencesStore(userDefaults: defaults)
        XCTAssertEqual(other.pingModel(for: .antigravity), .fixed(slug: "gemini-sample"))
        XCTAssertFalse(other.automaticPingEnabled(for: .antigravity))
        XCTAssertEqual(UsageWindowProbeLiveProcessRunner.listedModels([
            ["slug": "hidden", "visibility": "hide"], ["slug": "visible", "visibility": "list"],
            ["slug": "bad\n"], ["slug": "visible"], ["slug": "auto-luna"]
        ]), ["visible"])
    }
}
