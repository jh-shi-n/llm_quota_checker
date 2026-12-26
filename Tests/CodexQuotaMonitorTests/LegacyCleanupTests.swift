import Darwin
import Foundation
import XCTest
@testable import ProviderClaude

final class LegacyCleanupTests: XCTestCase {
    private func fixture() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("test home's " + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        let original = #"{"statusLine":{"type":"command","command":"echo 'kept'"},"env":{"OTHER":"ok"},"theme":"dark"}"#
        try Data(original.utf8).write(to: home.appendingPathComponent("settings.json"))
        try ClaudeStatusLineConnection.install(home: home, appExecutable: home.appendingPathComponent("old app"),
                                               cliExecutable: home.appendingPathComponent("claude"))
        try ClaudeTelemetryConnection.install(home: home, endpoint: try XCTUnwrap(URL(
            string: "http://127.0.0.1:43187/\(UUID().uuidString)/v1/metrics")))
        return home
    }

    func testEditedScriptAndSharedSettingsAreNotDetached() throws {
        let home = try fixture()
        let script = ClaudeStatusLineConnection.script(home: home)
        try Data("#!/bin/sh\necho custom".utf8).write(to: script)
        let cleanup = try XCTUnwrap(LegacyCleanup(home: home))
        XCTAssertFalse(cleanup.statusLine)
        XCTAssertTrue(cleanup.telemetry)
        try cleanup.apply(approved: true)
        XCTAssertTrue(ClaudeStatusLineConnection.isInstalled(home: home))
        XCTAssertEqual(try String(contentsOf: script, encoding: .utf8), "#!/bin/sh\necho custom")
        XCTAssertNil(LegacyCleanup(home: home))
    }

    func testSameNameReplacementAndSettingsEditsInvalidateApproval() throws {
        let home = try fixture()
        let plan = try XCTUnwrap(LegacyCleanup(home: home))
        let script = ClaudeStatusLineConnection.script(home: home)
        try Data(contentsOf: script).write(to: script, options: .atomic)
        XCTAssertThrowsError(try plan.apply(approved: true))
        let next = try XCTUnwrap(LegacyCleanup(home: home))
        let settings = home.appendingPathComponent("settings.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        json["theme"] = "light"
        let edited = try JSONSerialization.data(withJSONObject: json)
        try edited.write(to: settings)
        XCTAssertThrowsError(try next.apply(approved: true))
        XCTAssertEqual(try Data(contentsOf: settings), edited)
        XCTAssertTrue(ClaudeTelemetryConnection.isInstalled(home: home))
    }

    func testUnknownArtifactsAloneNeverAuthorizeCleanup() throws {
        let home = try fixture()
        try XCTUnwrap(LegacyCleanup(home: home)).apply(approved: true)
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["quota.json", "capture.lock", "official-tokens.json", "model-\(UUID()).json"] {
            try Data("{}".utf8).write(to: folder.appendingPathComponent(name))
        }
        XCTAssertNil(LegacyCleanup(home: home))
    }

    func testPartialStagingFailureLeavesNoFalseBackupAndCanRetry() throws {
        let home = try fixture()
        let plan = try XCTUnwrap(LegacyCleanup(home: home))
        let files = try XCTUnwrap(LegacyCleanupFiles(home))
        let original = try XCTUnwrap(files.read("settings.json"))
        XCTAssertThrowsError(try files.commit(backup: plan.backupURL.lastPathComponent,
            originals: ["settings.json": original], replacement: Data("{}".utf8),
            write: { file, data in
                try file.write(contentsOf: data.prefix(1))
                throw CocoaError(.fileWriteOutOfSpace)
            }, beforeRollback: {}, beforeMove: { _ in }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.backupURL.path))
        XCTAssertEqual(files.read("settings.json"), original)
        try plan.apply(approved: true)
        XCTAssertEqual(try Data(contentsOf: plan.backupURL.appendingPathComponent("settings.json")), original.data)
    }

    func testFailureRestoresOriginalFilesAndRetryCreatesPrivateBackup() throws {
        let home = try fixture()
        let settings = home.appendingPathComponent("settings.json")
        let originals = try XCTUnwrap(LegacyCleanup(home: home))
        let bytes = try originals.affectedFiles.map { try Data(contentsOf: home.appendingPathComponent($0)) }
        XCTAssertThrowsError(try originals.apply(approved: true) { name in
            if name == "telemetry-connection.json" { throw CocoaError(.fileWriteUnknown) }
        })
        for (index, name) in originals.affectedFiles.enumerated() {
            XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent(name)), bytes[index])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: originals.backupURL.path))
        let retry = originals
        try retry.apply(approved: true)
        let attributes = try FileManager.default.attributesOfItem(atPath: retry.backupURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        for (index, name) in retry.affectedFiles.enumerated() {
            let backup = retry.backupURL.appendingPathComponent((name as NSString).lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: backup), bytes[index])
        }
        let mode = try FileManager.default.attributesOfItem(atPath: settings.path)[.posixPermissions] as? NSNumber
        let priorMode = try FileManager.default.attributesOfItem(atPath: retry.backupURL.appendingPathComponent("settings.json").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode, priorMode)
        let restored = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        XCTAssertEqual(restored["theme"] as? String, "dark")
        XCTAssertEqual(restored["env"] as? [String: String], ["OTHER": "ok"])
        XCTAssertEqual((restored["statusLine"] as? [String: String])?["command"], "echo 'kept'")
        XCTAssertNil(LegacyCleanup(home: home))
    }

    func testBackupNeverOverwritesConcurrentChangesDuringRollback() throws {
        let home = try fixture()
        let settings = home.appendingPathComponent("settings.json")
        let before = try Data(contentsOf: settings)
        let edited = Data(#"{"theme":"changed"}"#.utf8)
        let plan = try XCTUnwrap(LegacyCleanup(home: home))
        XCTAssertThrowsError(try plan.apply(approved: true) { name in
            if name == "connection.json" {
                try edited.write(to: settings, options: .atomic)
                throw CocoaError(.fileWriteUnknown)
            }
        })
        XCTAssertEqual(try Data(contentsOf: settings), edited)
        XCTAssertEqual(try Data(contentsOf: plan.backupURL.appendingPathComponent("settings.json")), before)
    }

    func testRollbackRechecksAnEditAtTheSwapBoundary() throws {
        let home = try fixture()
        let settings = home.appendingPathComponent("settings.json")
        let before = try Data(contentsOf: settings)
        let edited = Data(#"{"theme":"changed"}"#.utf8)
        let plan = try XCTUnwrap(LegacyCleanup(home: home))
        XCTAssertThrowsError(try plan.apply(approved: true, beforeRollback: {
            try edited.write(to: settings, options: .atomic)
        }) { name in
            if name == "statusline.sh" { throw CocoaError(.fileWriteUnknown) }
        })
        XCTAssertEqual(try Data(contentsOf: settings), edited)
        XCTAssertEqual(try Data(contentsOf: plan.backupURL.appendingPathComponent("settings.json")), before)
    }

    func testLegacyQuotaAndSessionMetadataRemainReadable() throws {
        let home = try fixture()
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        let id = UUID().uuidString
        let snapshot = ClaudeQuotaSnapshot(identity: "test", windows: [:])
        try JSONEncoder().encode(snapshot).write(to: ClaudeQuotaSnapshot.file(home: home))
        try JSONEncoder().encode("test").write(to: folder.appendingPathComponent("session-\(id).json"))
        try ClaudeSessionMetadata.write(payload: ["model": ["id": "claude-test"]], identity: "test",
                                        sessionID: id, home: home, now: Date())
        try XCTUnwrap(LegacyCleanup(home: home)).apply(approved: true)
        XCTAssertEqual(try ClaudeQuotaSnapshot.read(home: home), snapshot)
        XCTAssertEqual(ClaudeSessionMetadata.read(home: home, sessionID: id)?.model, "claude-test")
    }

    func testBusyCollectorAndDirectorySymlinkBlockChanges() throws {
        let home = try fixture()
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        let file = folder.appendingPathComponent("capture.lock")
        let fd = open(file.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let plan = try XCTUnwrap(LegacyCleanup(home: home))
        XCTAssertThrowsError(try plan.apply(approved: true))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let settings = home.appendingPathComponent("settings.json")
        let before = try Data(contentsOf: settings)
        let other = home.appendingPathComponent("other")
        try FileManager.default.moveItem(at: folder, to: other)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertNil(LegacyCleanup(home: home))
        XCTAssertThrowsError(try plan.apply(approved: true))
        XCTAssertEqual(try Data(contentsOf: settings), before)
    }
}
