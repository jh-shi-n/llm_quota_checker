import Foundation
import XCTest
@testable import ProviderClaude
@testable import QuotaCore
@testable import QuotaUI

@MainActor
final class ClaudePingTests: XCTestCase {
    private struct Fixture {
        let home: URL
        let adapter: ClaudeAdapter
        var calls: URL { home.appendingPathComponent("calls") }

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent(".claude-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let executable = home.appendingPathComponent("claude")
            let script = #"""
            #!/bin/sh
            set -eu
            root="$CLAUDE_CONFIG_DIR"
            if [ "$1" = "auth" ]; then
                /bin/cat "$root/login"
            elif [ "$1" = "--print" ] && [ "$2" = "/usage" ]; then
                /bin/cat "$root/usage"
            else
                test "$PWD" != "$root"
                printf '%s\n' "$@" >> "$root/calls"
                if [ -f "$root/switch" ]; then /bin/cp "$root/switch" "$root/login"; fi
                if [ -f "$root/stall" ]; then /bin/sleep 5; fi
                /bin/cat "$root/reply"
            fi
            """#
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let config = AccountConfig(id: "C1", home: home, position: .left, provider: .claude, connectionID: UUID())
            let cli = ClaudeCLI(executable: executable)
            adapter = ClaudeAdapter(config: config, quota: .init(cli: cli),
                                    tokens: .init(cli: cli), sessions: .init())
            try login()
            try write("reply", #"{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"SECRET_OUTPUT","usage":{"input_tokens":11,"cache_read_input_tokens":14,"cache_creation_input_tokens":2,"output_tokens":3}}"#)
        }

        func login(org: String = "first", name: String = "login", expired: Bool = false) throws {
            let until = expired ? "2020-01-01T00:00:00Z" : "2099-01-01T00:00:00Z"
            try write(name, #"{"loggedIn":true,"authMethod":"claude.ai","email":"user@example.invalid","orgId":"\#(org)","subscriptionType":"max","loginExpiresAt":"\#(until)"}"#)
        }

        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: home.appendingPathComponent(name))
        }

        func quota(_ session: String = "Current session: 0% used") async throws -> AccountSnapshot {
            let text = session + "\nCurrent week (all models): 22% used"
            try JSONSerialization.data(withJSONObject: ["is_error": false, "num_turns": 0,
                "total_cost_usd": 0, "result": text]).write(to: home.appendingPathComponent("usage"))
            var value = await adapter.fetchQuota()
            value.connectionID = adapter.config.connectionID
            XCTAssertEqual(value.status, .normal)
            XCTAssertEqual(value.secondaryWindowMinutes, 10080)
            XCTAssertEqual(value.planType, "max")
            return value
        }

        func cleanup() { try? FileManager.default.removeItem(at: home) }
    }

    func testIsolatedClaudePingUsesVerifiedFolderAndNoToolsOrSession() async throws {
        for (choice, model) in [(PingModelSelection.automatic, "haiku"), (.fixed(slug: "sonnet"), "sonnet")] {
            let f = try Fixture()
            defer { f.cleanup() }
            let state = try await f.quota()
            XCTAssertEqual(state.primaryWindowMinutes, 300)
            XCTAssertNil(state.primaryResetAt)
            XCTAssertTrue(UsageWindowProbeSection(account: state).canRun)
            let anchor = try XCTUnwrap(f.adapter.windowAnchor)
            let result = await anchor.ping(selection: choice, expected: state)
            XCTAssertTrue(result.isSuccess, result.userMessage)
            XCTAssertNotNil(result.executedAt)
            XCTAssertEqual(result.usage?.totalTokensIncludingComponents, 30)
            XCTAssertEqual(result.commandMetadata.modelIdentifier, model)
            XCTAssertTrue(result.commandMetadata.isEphemeral)
            XCTAssertFalse(String(describing: result).contains("SECRET_OUTPUT"))
            let args = try String(contentsOf: f.calls, encoding: .utf8).components(separatedBy: "\n")
            for flag in ["--safe-mode", "--no-session-persistence", "--strict-mcp-config", "--disable-slash-commands",
                         "--no-chrome", "--print"] {
                XCTAssertEqual(args.filter { $0 == flag }.count, 1)
            }
            for (flag, expected) in ["--model": model, "--tools": "", "--max-turns": "1",
                                     "--permission-mode": "dontAsk", "--output-format": "json"] {
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: flag)) + 1], expected)
            }
            XCTAssertFalse(args.contains("/usage"))
            XCTAssertFalse(args.contains("--dangerously-skip-permissions"))
        }
    }

    func testWeeklyOnlyAndMalformedSessionAreDifferent() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try JSONSerialization.data(withJSONObject: ["is_error": false, "num_turns": 0, "total_cost_usd": 0,
            "result": "Current session: 0% used\nCurrent week (all models): unknown"])
            .write(to: f.home.appendingPathComponent("usage"))
        let invalidWeek = await f.adapter.fetchQuota()
        XCTAssertTrue(invalidWeek.ambiguousPingQuota)
        XCTAssertFalse(invalidWeek.hasPingBalance)
        let invalid = try await f.quota("Current session: unknown")
        XCTAssertNil(invalid.primaryWindowMinutes)
        XCTAssertFalse(invalid.hasOnlyWeeklyPingWindow)
        XCTAssertFalse(UsageWindowProbeSection(account: invalid).canRun)
        let denied = await f.adapter.ping(selection: .automatic, expected: invalid)
        XCTAssertEqual(denied.failureCategory, .rateLimited)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.calls.path))
        let weekly = try await f.quota("")
        XCTAssertNil(weekly.primaryUsedPercent)
        XCTAssertNil(weekly.primaryWindowMinutes)
        XCTAssertTrue(weekly.hasOnlyWeeklyPingWindow)
        XCTAssertTrue(UsageWindowProbeSection(account: weekly).canRun)
        let sent = await f.adapter.ping(selection: .fixed(slug: "opus"), expected: weekly)
        XCTAssertTrue(sent.isSuccess)
    }

    func testWrongOrChangedLoginAndUnsafeRequestsNeverLaunchAPing() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let state = try await f.quota()
        for reason in ["organization", "expired", "connection", "foreignModel", "unverified", "low", "stale", "logout"] {
            try f.login()
            var expected = state
            var choice = PingModelSelection.automatic
            switch reason {
            case "organization": try f.login(org: "other")
            case "expired": try f.login(expired: true)
            case "connection": expected.connectionID = UUID()
            case "foreignModel": choice = .fixed(slug: "gemini-low")
            case "unverified": expected.verifiedLoginID = nil
            case "low": expected.primaryRemainingPercent = 0
            case "stale": expected.lastUpdated = Date().addingTimeInterval(-90)
            default: try f.write("login", #"{"loggedIn":false}"#)
            }
            let result = await f.adapter.ping(selection: choice, expected: expected)
            XCTAssertFalse(result.isSuccess, reason)
            XCTAssertNil(result.executedAt, reason)
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.calls.path), reason)
        }
    }

    func testClaudeRequiresAReplyOrPositiveUsageAfterSuccess() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let state = try await f.quota()
        let messages = [
            (#"{}"#, false),
            (#"{"result":"  ","usage":{"input_tokens":0,"output_tokens":0}}"#, false),
            (#"{"result":"SECRET_REPLY"}"#, true),
            (#"{"usage":{"input_tokens":12,"output_tokens":1}}"#, true)
        ]
        for (fields, accepted) in messages {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fields.utf8)) as? [String: Any])
            object["type"] = "result"
            object["subtype"] = "success"
            object["is_error"] = false
            object["num_turns"] = 1
            try f.write("reply", String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
            let result = await f.adapter.ping(selection: .automatic, expected: state)
            XCTAssertEqual(result.isSuccess, accepted)
            XCTAssertEqual(result.failureCategory, accepted ? nil : .emptyResponse)
            XCTAssertNotNil(result.executedAt)
            XCTAssertFalse(String(describing: result).contains("SECRET_REPLY"))
        }
    }

    func testChangedOrganizationOrInvalidResponseDoesNotReportSuccess() async throws {
        for reason in ["switch", "unrecognized", "error", "zeroTurns", "empty"] {
            let f = try Fixture()
            defer { f.cleanup() }
            let state = try await f.quota()
            switch reason {
            case "switch": try f.login(org: "second", name: "switch")
            case "empty": try f.write("reply", "  \n")
            case "error": try f.write("reply", #"{"type":"result","subtype":"success","is_error":true,"num_turns":1}"#)
            case "zeroTurns": try f.write("reply", #"{"type":"result","subtype":"success","is_error":false,"num_turns":0}"#)
            default: try f.write("reply", "SECRET_OUTPUT")
            }
            let result = await f.adapter.ping(selection: .automatic, expected: state)
            let expected: UsageWindowProbeFailureCategory = switch reason {
            case "switch": .authenticationFailure
            case "empty": .emptyResponse
            case "error": .commandFailure
            default: .malformedOutput
            }
            XCTAssertEqual(result.failureCategory, expected)
            XCTAssertNotNil(result.executedAt, reason)
            XCTAssertFalse(result.userMessage.contains("SECRET_OUTPUT"))
            XCTAssertEqual(try String(contentsOf: f.calls, encoding: .utf8).components(separatedBy: "--print").count, 2)
        }
    }

    func testCancellingInFlightClaudeCommandStopsTheProcess() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let state = try await f.quota()
        try f.write("stall", "")
        let job = Task { await f.adapter.ping(selection: .automatic, expected: state) }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: f.calls.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.calls.path))
        job.cancel()
        let result = await job.value
        XCTAssertTrue(result.isCancelled)
        XCTAssertNotNil(result.executedAt)
    }
}
