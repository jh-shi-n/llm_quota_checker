import QuotaCore
import QuotaInfrastructure
import Foundation
package struct LocalSessionDeduplicator {
    private var files = Set<String>()
    private var responses: [TokenUsageResponseKey: TokenUsageResponseRecord] = [:]

    /// 심볼릭 링크·하드 링크의 동일 파일 여부 확인
    mutating func insert(file: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path),
              let device = attributes[.systemNumber], let inode = attributes[.systemFileNumber] else {
            return files.insert(file.resolvingSymlinksInPath().path).inserted
        }
        return files.insert("\(device):\(inode)").inserted
    }

    /// 동일 응답 충돌 시 필드별 최댓값 병합
    mutating func merge(response: TokenUsageResponseRecord) {
        responses[response.key] = responses[response.key].map { $0.merging(response) } ?? response
    }

    /// 병합 결과의 안정된 순서 반환
    var mergedResponses: [TokenUsageResponseRecord] {
        responses.values.sorted {
            if $0.threadID != $1.threadID { return $0.threadID < $1.threadID }
            return $0.responseID < $1.responseID
        }
    }
}
