import Foundation
import XCTest

/// F-01. 가짜 계정의 파일 내용은 읽지 않고 시나리오 전후의 메타데이터를 비교한다.
/// 테스트가 만든 파일을 지우기 전에 defer로 호출한다.
func checkAccountFolder(_ home: URL, file: StaticString = #filePath, line: UInt = #line) throws -> () -> Void {
    struct Entry: Equatable {
        let size: UInt64
        let modified: Date
        let type: FileAttributeType
    }
    func snapshot() throws -> [String: Entry] {
        let manager = FileManager.default
        var result = [String: Entry]()
        for path in try manager.subpathsOfDirectory(atPath: home.path) {
            let attributes = try manager.attributesOfItem(atPath: home.appendingPathComponent(path).path)
            guard let size = attributes[.size] as? NSNumber, let modified = attributes[.modificationDate] as? Date,
                  let type = attributes[.type] as? FileAttributeType else { throw CocoaError(.fileReadUnknown) }
            result[path] = Entry(size: size.uint64Value, modified: modified, type: type)
        }
        return result
    }
    let before = try snapshot()
    return {
        do {
            let after = try snapshot()
            XCTAssertEqual(after, before, file: file, line: line)
        } catch {
            XCTFail("계정 폴더 재검사 실패 \(error)", file: file, line: line)
        }
    }
}
