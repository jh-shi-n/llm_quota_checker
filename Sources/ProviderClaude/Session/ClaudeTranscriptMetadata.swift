import QuotaCore
import QuotaInfrastructure
// 목적: Claude 메인 세션의 제목·모델·추론 등급만 제한적으로 추출
// 이용처: 활성 세션의 제목 갱신과 statusline 누락 시 모델 표시
// 사용방법: 분리 작업에서 read(home:sessionID:) 호출
// 실행 예시: ClaudeTranscriptMetadata().read(home: folder, sessionID: id)
import Darwin
import Foundation

/// NSCache is thread safe. Each provider owns its bounded, memory-only metadata cache.
package final class ClaudeTranscriptMetadata: @unchecked Sendable {
    private let cache = NSCache<NSURL, Cached>()
    init() { cache.countLimit = 64 }

    static let maximumBytes = 256 * 1024
    static let maximumLines = 2048
    static let maximumDirectories = 512
    private static let maximumTitleBytes = 4096
    private static let windowsPerRead = 8

    struct Metadata {
        var model: String?
        var effort: String?
        fileprivate var label: Label?
        var title: String? { label?.value }
        var hasCustomTitle: Bool { label?.custom == true }
    }

    fileprivate struct Label: Equatable {
        let value: String
        let custom: Bool
        let offset: UInt64
    }

    private final class Cached {
        let info: stat
        let metadata: Metadata

        let scannedThrough: UInt64

        init(_ info: stat, _ metadata: Metadata, scannedThrough: UInt64) {
            self.scannedThrough = scannedThrough
            self.info = info
            self.metadata = metadata
        }

        func sameFile(_ other: stat) -> Bool {
            info.st_dev == other.st_dev && info.st_ino == other.st_ino
        }

        func unchanged(_ other: stat) -> Bool {
            sameFile(other) && info.st_size == other.st_size
                && info.st_mtimespec.tv_sec == other.st_mtimespec.tv_sec
                && info.st_mtimespec.tv_nsec == other.st_mtimespec.tv_nsec
                && info.st_ctimespec.tv_sec == other.st_ctimespec.tv_sec
                && info.st_ctimespec.tv_nsec == other.st_ctimespec.tv_nsec
        }
    }

    private struct SessionTitle: Decodable {
        let type: String
        let sessionId: String
        let isSidechain: Bool?
        let agentId: String?
        let customTitle: String?
        let aiTitle: String?
    }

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

    /// 심볼릭 링크를 제외한 최대 512개 프로젝트 경로 탐색
    func read(home: URL, sessionID: String) -> Metadata? {
        guard UUID(uuidString: sessionID) != nil else { return nil }
        let projects = home.appendingPathComponent("projects")
        guard Self.isDirectory(projects),
              let enumerator = FileManager.default.enumerator(at: projects,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants]) else { return nil }
        for case let directory as URL in enumerator.prefix(Self.maximumDirectories) {
            guard Self.isDirectory(directory) else { continue }
            if let value = readMetadata(directory.appendingPathComponent(sessionID + ".jsonl"), sessionID: sessionID) { return value }
        }
        return nil
    }

    /// 프로젝트 루트·하위 디렉터리의 링크 제외
    private static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    /// Titles may be anywhere in the file. Copy only a verified label, never its source line.
    private func inspectTitles(_ data: Data, offset: UInt64, sessionID: String, metadata: inout Metadata) {
        let customMarker = Data("\"custom-title\"".utf8)
        let aiMarker = Data("\"ai-title\"".utf8)
        guard data.range(of: customMarker) != nil || data.range(of: aiMarker) != nil,
              let end = data.lastIndex(of: 10) else { return }
        let first = offset == 0 ? 0 : (data.firstIndex(of: 10) ?? end) + 1
        guard first < end else { return }
        let decoder = JSONDecoder()
        for line in data[first..<end].split(separator: 10).reversed() {
            guard line.count <= Self.maximumTitleBytes,
                  line.range(of: customMarker) != nil || line.range(of: aiMarker) != nil,
                  let record = try? decoder.decode(SessionTitle.self, from: line),
                  record.sessionId == sessionID, record.isSidechain != true, record.agentId == nil,
                  record.type == "custom-title" || record.type == "ai-title" else { continue }
            let custom = record.type == "custom-title"
            let position = offset + UInt64(line.startIndex)
            if let current = metadata.label {
                if current.custom && !custom { continue }
                if current.custom == custom && current.offset >= position { continue }
            }
            guard let title = SessionActivityMetadataSanitizer.text(custom ? record.customTitle : record.aiTitle) else { continue }
            metadata.label = Label(value: title, custom: custom, offset: position)
            if custom { return }
        }
    }

    /// Only the newest complete assistant records in the last 256 KiB supply model information.
    private func inspectModel(_ data: Data, offset: UInt64, metadata: inout Metadata) {
        guard let end = data.lastIndex(of: 10) else { return }
        let first = offset == 0 ? 0 : (data.firstIndex(of: 10) ?? end) + 1
        guard first < end else { return }
        let decoder = JSONDecoder()
        let lines = data[first..<end].split(separator: 10, omittingEmptySubsequences: false)
        for line in lines.reversed().prefix(Self.maximumLines) {
            guard let entry = try? decoder.decode(Entry.self, from: line), entry.type == "assistant",
                  let model = entry.message?.model, SessionActivityMetadataSanitizer.modelIdentifier(model) != nil
            else { continue }
            metadata.model = model
            metadata.effort = SessionActivityMetadataSanitizer.reasoningEffort(entry.effort)
            return
        }
    }

    private func readMetadata(_ file: URL, sessionID: String) -> Metadata? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else { return nil }
        let size = UInt64(info.st_size)
        let window = UInt64(Self.maximumBytes)
        let overlap = UInt64(Self.maximumTitleBytes + 1)
        let tailStart = size > window ? size - window : 0
        let previous = cache.object(forKey: file as NSURL)
        var metadata = Metadata()
        var cursor: UInt64 = 0

        // Include one preceding byte and enough following bytes to validate a split record.
        func inspect(from start: UInt64, through end: UInt64, model: Bool = false) throws {
            let offset = start > 0 ? start - 1 : 0
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: Int(min(size, end + overlap) - offset)) else { return }
            inspectTitles(data, offset: offset, sessionID: sessionID, metadata: &metadata)
            if model { inspectModel(data, offset: offset, metadata: &metadata) }
        }

        do {
            if let previous, previous.unchanged(info) {
                metadata = previous.metadata
                cursor = previous.scannedThrough
            } else {
                if let previous, previous.sameFile(info), info.st_size > previous.info.st_size {
                    // Revalidate the old label even when it lands exactly at a new chunk boundary.
                    if let label = previous.metadata.label {
                        try inspect(from: label.offset, through: label.offset)
                    }
                    if previous.metadata.label == nil || previous.metadata.label == metadata.label {
                        cursor = previous.scannedThrough
                        if cursor == UInt64(previous.info.st_size) {
                            cursor = cursor > overlap ? cursor - overlap : 0
                        }
                    }
                }
                try inspect(from: tailStart, through: size, model: true)
            }
            // Bound cold-start work per poll. Resume the remaining gap, including on an idle file.
            if metadata.hasCustomTitle, let label = metadata.label, label.offset >= tailStart { cursor = size }
            for _ in 0..<Self.windowsPerRead {
                guard cursor < tailStart, !Task.isCancelled else { break }
                let end = min(cursor + window, tailStart)
                try inspect(from: cursor, through: end)
                cursor = end
            }
            if cursor >= tailStart { cursor = size }
            guard !Task.isCancelled else { return nil }
            cache.setObject(Cached(info, metadata, scannedThrough: cursor), forKey: file as NSURL)
            return metadata.model != nil || metadata.title != nil ? metadata : nil
        } catch { return nil }
    }
}
