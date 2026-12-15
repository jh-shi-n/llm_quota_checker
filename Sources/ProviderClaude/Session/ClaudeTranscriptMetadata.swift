import QuotaCore
import QuotaInfrastructure
// 목적: Claude transcript 끝부분의 모델·추론 등급만 제한적으로 추출
// 이용처: statusline 메타데이터가 없는 활성 세션의 모델 표시
// 사용방법: 분리 작업에서 read(home:sessionID:) 호출
// 실행 예시: ClaudeTranscriptMetadata.read(home: folder, sessionID: id)
import Darwin
import Foundation

/// 원문을 보관하지 않는 세션별 모델 fallback
package enum ClaudeTranscriptMetadata {
    static let maximumBytes = 256 * 1024
    static let maximumLines = 2048
    static let maximumDirectories = 512

    /// 내용 필드를 디코딩 대상에서 제외한 assistant 메타데이터
    private struct Entry: Decodable {
        let type: String
        let message: Message?
        let effort: String?

        private enum CodingKeys: String, CodingKey { case type, message, effort }

        /// effort의 자료형 오류와 모델 유효성 판정 분리
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            type = try values.decode(String.self, forKey: .type)
            message = try values.decodeIfPresent(Message.self, forKey: .message)
            effort = try? values.decode(String.self, forKey: .effort)
        }

        /// 모델 식별자만 허용하는 메시지 투영
        struct Message: Decodable {
            let model: String?
        }
    }

    private struct Login: Decodable {
        struct Account: Decodable {
            let emailAddress: String
            let accountUuid: String
            let organizationUuid: String
        }
        let oauthAccount: Account
    }

    static func owner(home: URL, email: String) -> String? {
        let standard = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let file = home.standardizedFileURL.path == standard.standardizedFileURL.path
            ? home.deletingLastPathComponent().appendingPathComponent(".claude.json")
            : home.appendingPathComponent(".claude.json")
        guard let attrs = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attrs.isRegularFile == true, attrs.isSymbolicLink == false, (attrs.fileSize ?? Int.max) <= 16 * 1024 * 1024,
              let data = try? Data(contentsOf: file),
              let login = try? JSONDecoder().decode(Login.self, from: data).oauthAccount,
              login.emailAddress.lowercased() == email.lowercased() else { return nil }
        return SessionOwner.key(user: login.accountUuid, workspace: login.organizationUuid)
    }

    private struct Identity: Decodable {
        let sessionId: String
        let accountUuid: String?
        let organizationUuid: String?
    }

    /// Validate the session against the authenticated profile, never use the message body.
    static func matchesOwner(home: URL, sessionID: String, owner: String) -> Bool {
        let root = home.appendingPathComponent("projects")
        guard UUID(uuidString: sessionID) != nil, isDirectory(root),
              let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return false }
        let files = dirs.prefix(maximumDirectories).filter(isDirectory)
            .map { $0.appendingPathComponent(sessionID + ".jsonl") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard files.count == 1, let url = files.first else { return false }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        let decoder = JSONDecoder()
        var matched = false
        let size = UInt64(info.st_size)
        let tail = size > UInt64(maximumBytes) ? size - UInt64(maximumBytes) : 0
        for start in tail == 0 ? [UInt64(0)] : [0, tail] {
            guard (try? file.seek(toOffset: start)) != nil, let data = try? file.read(upToCount: maximumBytes) else { return false }
            let rows = data.split(separator: 10, omittingEmptySubsequences: false).dropFirst(start == 0 ? 0 : 1).dropLast()
            // A short file can also contain thousands of small events.
            let selected = start > 0 ? rows.suffix(maximumLines) : rows.prefix(maximumLines)
            let endRows = tail == 0 && rows.count > maximumLines ? rows.dropFirst(maximumLines).suffix(maximumLines) : rows.prefix(0)
            for line in selected + endRows {
                guard let item = try? decoder.decode(Identity.self, from: line), item.sessionId == sessionID else { continue }
                if item.accountUuid != nil || item.organizationUuid != nil {
                    guard SessionOwner.key(user: item.accountUuid, workspace: item.organizationUuid) == owner else { return false }
                    matched = true
                }
            }
        }
        return matched
    }

    /// 심볼릭 링크를 제외한 최대 512개 프로젝트 경로 탐색
    static func read(home: URL, sessionID: String) -> (model: String, effort: String?)? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let projects = home.appendingPathComponent("projects")
        guard isDirectory(projects),
              let enumerator = FileManager.default.enumerator(at: projects,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants]) else { return nil }
        for case let directory as URL in enumerator.prefix(maximumDirectories) {
            guard isDirectory(directory) else { continue }
            if let value = readTail(directory.appendingPathComponent(sessionID + ".jsonl")) { return value }
        }
        return nil
    }

    /// 프로젝트 루트·하위 디렉터리의 링크 제외
    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    /// 일반 파일의 마지막 256 KiB·완성된 2048줄에서 최신 유효 모델 추출
    private static func readTail(_ file: URL) -> (model: String, effort: String?)? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        do {
            let size = try handle.seekToEnd()
            let offset = size > UInt64(maximumBytes) ? size - UInt64(maximumBytes) : 0
            try handle.seek(toOffset: offset)
            guard var data = try handle.read(upToCount: maximumBytes),
                  let end = data.lastIndex(of: 10) else { return nil }
            data = Data(data[...end])
            if offset > 0 {
                guard let start = data.firstIndex(of: 10) else { return nil }
                data = Data(data[data.index(after: start)...])
            }
            let decoder = JSONDecoder()
            for line in data.split(separator: 10, omittingEmptySubsequences: false).dropLast().reversed().prefix(maximumLines) {
                guard let entry = try? decoder.decode(Entry.self, from: Data(line)), entry.type == "assistant",
                      let model = entry.message?.model,
                      SessionActivityMetadataSanitizer.modelIdentifier(model) != nil else { continue }
                return (model, SessionActivityMetadataSanitizer.reasoningEffort(entry.effort))
            }
        } catch { return nil }
        return nil
    }
}
