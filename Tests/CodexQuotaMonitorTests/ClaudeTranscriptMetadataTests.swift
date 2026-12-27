@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import ProviderClaude
// 목적: Claude 모델 fallback의 fixture 기반 동작·읽기 제한 검증
// 이용처: 활성 세션 모델 표시 회귀 방지
// 사용방법: 임시 홈에 레지스트리·모델 필드만 생성하여 검증
// 실행 예시: swift test --filter ClaudeTranscriptMetadataTests
import Foundation
import XCTest

/// 실제 Claude 홈과 대화 내용 없이 메타데이터만 검증
@MainActor
final class ClaudeTranscriptMetadataTests: XCTestCase {
    private let id = "00000000-0000-0000-0000-000000000042"

    /// 레지스트리와 프로젝트 디렉터리 생성 및 종료 시 삭제
    private func withHome(_ body: (URL, URL) async throws -> Void) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let sessions = home.appendingPathComponent("sessions")
        let project = home.appendingPathComponent("projects/-fixture-project")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["pid": 42, "kind": "interactive", "entrypoint": "cli",
            "sessionId": id, "updatedAt": Date().timeIntervalSince1970 * 1000])
            .write(to: sessions.appendingPathComponent("42.json"))
        try await body(home, project.appendingPathComponent(id + ".jsonl"))
    }

    /// 모델 필드만 포함하는 JSONL fixture 생성
    private func assistant(_ model: String = "claude-opus-5-5", effort: String? = "medium") throws -> Data {
        var object: [String: Any] = ["type": "assistant", "message": ["model": model]]
        object["effort"] = effort
        return try JSONSerialization.data(withJSONObject: object) + Data([10])
    }

    /// 실제 프로세스 조회 없이 분리 작업을 통한 활성 세션 조회
    private func session(_ home: URL) async throws -> SessionActivityMainSession {
        let snapshot = await ClaudeSessionActivityProvider(isAlive: { _, _ in true }).snapshot(accountID: "C1", home: home)
        XCTAssertEqual(snapshot.state, .available)
        return try XCTUnwrap(snapshot.sessions.first)
    }

    func testOnlyMainTitleMetadataCanReplaceADerivedClaudeName() async throws {
        try await withHome { home, file in
            let registry = home.appendingPathComponent("sessions/42.json")
            var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: registry)) as? [String: Any])
            data["name"] = "처음 이름"
            data["nameSource"] = "derived"
            try JSONSerialization.data(withJSONObject: data).write(to: registry)
            let first = try await session(home)
            XCTAssertEqual(first.title, "처음 이름")
            let generated = """
            {"type":"ai-title","aiTitle":"맥락에 맞는 이름","sessionId":"\(id)"}
            {"type":"last-prompt","lastPrompt":"private","sessionId":"\(id)"}
            {"type":"ai-title","aiTitle":"잘못된 이름","sessionId":"\(UUID())"}
            {"type":"custom-title","customTitle":"하위 대화","sessionId":"\(id)","isSidechain":true}
            {"type":"custom-title","customTitle":"에이전트","sessionId":"\(id)","agentId":"child"}
            {"type":"custom-title","customTitle":"/private/file","sessionId":"\(id)"}

            """
            try (Data(generated.utf8) + assistant()).write(to: file)
            let second = try await session(home)
            XCTAssertEqual(second.title, "맥락에 맞는 이름")
            XCTAssertEqual(second.id, first.id)
            XCTAssertEqual(second.model, "Claude-Opus-5-5")
            let explicit = """
            {"type":"custom-title","customTitle":"직접 정한 이름","sessionId":"\(id)"}

            """
            try Data((explicit + generated).utf8).write(to: file)
            let third = try await session(home)
            XCTAssertEqual(third.title, "직접 정한 이름")
            data["name"] = "사용자가 변경한 이름"
            data["nameSource"] = "custom"
            try JSONSerialization.data(withJSONObject: data).write(to: registry)
            let fourth = try await session(home)
            XCTAssertEqual(fourth.title, "사용자가 변경한 이름")
            data.removeValue(forKey: "nameSource")
            try JSONSerialization.data(withJSONObject: data).write(to: registry)
            let legacy = try await session(home)
            XCTAssertEqual(legacy.title, "직접 정한 이름")
        }
    }

    func testLongClaudeSessionRetainsOnlyVerifiedMainTitlesWhenTheFileChanges() async throws {
        try await withHome { home, file in
            let reader = ClaudeTranscriptMetadata()
            let padding = Data(repeating: 32, count: ClaudeTranscriptMetadata.maximumBytes + 50) + Data([10])
            func title(_ name: String, custom: Bool = false) throws -> Data {
                let key = custom ? "customTitle" : "aiTitle"
                return try JSONSerialization.data(withJSONObject: [
                    "type": custom ? "custom-title" : "ai-title", "sessionId": id, key: name
                ]) + Data([10])
            }
            func append(_ data: Data) throws {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            }
            func current() -> String? { reader.read(home: home, sessionID: id)?.title }
            try (title("시작 제목") + assistant() + padding).write(to: file)
            XCTAssertEqual(current(), "시작 제목")
            XCTAssertNil(reader.read(home: home, sessionID: id)?.model)
            try append(title("새로운 맥락"))
            XCTAssertEqual(current(), "새로운 맥락")
            try append(padding + assistant("claude-sonnet-4-6"))
            XCTAssertEqual(current(), "새로운 맥락")
            XCTAssertEqual(reader.read(home: home, sessionID: id)?.model, "claude-sonnet-4-6")
            try (title("사용자 제목", custom: true) + padding + title("자동 제목")).write(to: file)
            XCTAssertEqual(current(), "사용자 제목")
            try append(title("다시 이름 변경", custom: true))
            XCTAssertEqual(current(), "다시 이름 변경")
            try assistant().write(to: file)
            XCTAssertNil(current())
            try title("교체된 파일").write(to: file, options: .atomic)
            XCTAssertEqual(current(), "교체된 파일")
        }
    }

    func testClaudeTitleAtWindowBoundarySurvivesColdStartAndDenseLog() async throws {
        try await withHome { home, file in
            let size = ClaudeTranscriptMetadata.maximumBytes
            let line = try JSONSerialization.data(withJSONObject: [
                "type": "ai-title", "aiTitle": "중간 제목", "sessionId": id
            ]) + Data([10])
            let prefix = Data(repeating: 32, count: size + 100) + Data([10])
            let suffix = Data(repeating: 32, count: size - line.count) + Data([10])
            let reader = ClaudeTranscriptMetadata()
            try (prefix + line).write(to: file)
            XCTAssertEqual(reader.read(home: home, sessionID: id)?.title, "중간 제목")
            let output = try FileHandle(forWritingTo: file)
            try output.seekToEnd()
            try output.write(contentsOf: suffix)
            try output.close()
            XCTAssertEqual(reader.read(home: home, sessionID: id)?.title, "중간 제목")
            XCTAssertEqual(ClaudeTranscriptMetadata().read(home: home, sessionID: id)?.title, "중간 제목")
            let shortLines = Data(String(repeating: "{}\n", count: 3000).utf8)
            try (line + shortLines + prefix).write(to: file, options: .atomic)
            XCTAssertEqual(reader.read(home: home, sessionID: id)?.title, "중간 제목")
        }
    }

    func testClaudeTitleSearchContinuesAcrossBoundedReadsWithoutDecodingPartialLines() async throws {
        try await withHome { home, file in
            let size = ClaudeTranscriptMetadata.maximumBytes
            let reader = ClaudeTranscriptMetadata()
            let line = try JSONSerialization.data(withJSONObject: [
                "type": "custom-title", "customTitle": "직접 변경", "sessionId": id
            ]) + Data([10])
            let prefix = Data(repeating: 32, count: size * 9 - 16) + Data([10])
            let suffix = Data(repeating: 32, count: size + 12) + Data([10])
            try (prefix + line + suffix + line.dropLast()).write(to: file)
            XCTAssertNil(reader.read(home: home, sessionID: id)?.title)
            XCTAssertEqual(reader.read(home: home, sessionID: id)?.title, "직접 변경")
            try line.dropLast().write(to: file, options: .atomic)
            XCTAssertNil(reader.read(home: home, sessionID: id)?.title)
        }
    }

    /// 메타데이터 파일 없는 활성 세션의 모델·effort 추출
    func testModelAndEffort() async throws {
        try await withHome { home, file in
            try assistant().write(to: file)
            let value = try await session(home)
            XCTAssertEqual(value.model, "Claude-Opus-5-5")
            XCTAssertEqual(value.reasoningEffort, "medium")
        }
    }

    /// 모델 전환 후 최신 assistant의 모델·effort 선택
    func testLatestAssistantWins() async throws {
        try await withHome { home, file in
            try (assistant() + assistant("claude-sonnet-4-6", effort: "high")).write(to: file)
            let value = try await session(home)
            XCTAssertEqual(value.model, "Claude-Sonnet-4-6")
            XCTAssertEqual(value.reasoningEffort, "high")
        }
    }

    /// 도구 스키마 유형의 모델·effort 필드 무시
    func testToolSchemaLinesIgnored() async throws {
        try await withHome { home, file in
            var data = try assistant()
            for type in ["api-request", "api-request-start", "attachment"] {
                data += try JSONSerialization.data(withJSONObject: ["type": type, "message": ["model": "claude-sonnet-4-6"],
                    "model": "claude-sonnet-4-6", "effort": "high"])
                data += Data([10])
            }
            try data.write(to: file)
            let value = try await session(home)
            XCTAssertEqual(value.model, "Claude-Opus-5-5")
        }
    }

    /// synthetic·잘못된 식별자·불완전한 마지막 줄 무시
    func testInvalidAndIncompleteLinesIgnored() async throws {
        try await withHome { home, file in
            var data = try assistant() + assistant("<synthetic>") + assistant("invalid/model")
            data += Data("{invalid}\n".utf8)
            data += try assistant("claude-sonnet-4-6").dropLast()
            try data.write(to: file)
            let value = try await session(home)
            XCTAssertEqual(value.model, "Claude-Opus-5-5")
        }
    }

    /// 누락·잘못된 effort에서 이전 등급을 가져오지 않고 모델만 표시
    func testMissingOrInvalidEffort() async throws {
        for effort in [nil, "unsupported"] as [String?] {
            try await withHome { home, file in
                try (assistant() + assistant("claude-sonnet-4-6", effort: effort)).write(to: file)
                let value = try await session(home)
                XCTAssertEqual(value.model, "Claude-Sonnet-4-6")
                XCTAssertNil(value.reasoningEffort)
            }
        }
    }

    /// 문자열이 아닌 effort도 모델 표시를 방해하지 않는지 검증
    func testNonStringEffort() async throws {
        try await withHome { home, file in
            try (JSONSerialization.data(withJSONObject: ["type": "assistant", "message": ["model": "claude-opus-5-5"], "effort": 42])
                + Data([10])).write(to: file)
            let value = try await session(home)
            XCTAssertEqual(value.model, "Claude-Opus-5-5")
            XCTAssertNil(value.reasoningEffort)
        }
    }

    /// 대용량 파일의 앞부분 무시 및 끝부분 모델 추출
    func testOversizedFileReadsOnlyTail() async throws {
        try await withHome { home, file in
            let prefix = try assistant() + Data(repeating: 32, count: ClaudeTranscriptMetadata.maximumBytes + 100) + Data([10])
            try prefix.write(to: file)
            let value = try await session(home)
            XCTAssertNil(value.model)
            try (prefix + assistant("claude-sonnet-4-6")).write(to: file)
            let latest = try await session(home)
            XCTAssertEqual(latest.model, "Claude-Sonnet-4-6")
        }
    }

    /// 줄 수 상한보다 오래된 모델 제외
    func testLineLimit() async throws {
        try await withHome { home, file in
            try (assistant() + Data(repeating: 10, count: ClaudeTranscriptMetadata.maximumLines)).write(to: file)
            let value = try await session(home)
            XCTAssertNil(value.model)
        }
    }

    /// transcript 부재 시 모델 수신 대기 상태 유지
    func testMissingTranscript() async throws {
        try await withHome { home, _ in
            let value = try await session(home)
            XCTAssertNil(value.model)
        }
    }

    /// transcript 파일의 심볼릭 링크 건너뛰기
    func testSymlinkFileSkipped() async throws {
        try await withHome { home, file in
            let target = home.appendingPathComponent("fixture.jsonl")
            try assistant().write(to: target)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
            let value = try await session(home)
            XCTAssertNil(value.model)
        }
    }

    /// 프로젝트 하위 폴더와 projects 루트의 심볼릭 링크 건너뛰기
    func testSymlinkDirectoriesSkipped() async throws {
        for root in [false, true] {
            try await withHome { home, file in
                try assistant().write(to: file)
                let source = root ? home.appendingPathComponent("projects") : file.deletingLastPathComponent()
                let target = home.appendingPathComponent("moved")
                try FileManager.default.moveItem(at: source, to: target)
                try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
                let value = try await session(home)
                XCTAssertNil(value.model)
            }
        }
    }

    /// 기존 statusline 메타데이터의 우선 사용 유지
    func testLegacyMetadataStillWins() async throws {
        try await withHome { home, file in
            try assistant().write(to: file)
            let directory = ClaudeQuotaSnapshot.directory(home: home)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode("fixture").write(to: directory.appendingPathComponent("session-" + id + ".json"))
            try ClaudeSessionMetadata.write(payload: ["model": ["id": "claude-sonnet-4-6"], "effort": ["level": "low"]],
                identity: "fixture", sessionID: id, home: home, now: Date())
            let value = try await session(home)
            XCTAssertEqual(value.model, "Claude-Sonnet-4-6")
            XCTAssertEqual(value.reasoningEffort, "low")
        }
    }
}
