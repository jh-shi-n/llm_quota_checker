import Foundation
import XCTest
@testable import QuotaCore
@testable import QuotaInfrastructure

private actor ModelSource {
    var calls = 0
    func fetch(_ service: ProviderID) async -> [String] {
        calls += 1
        try? await Task.sleep(for: .milliseconds(30))
        return calls == 1 ? ["gemini-low"] : []
    }
}

@MainActor
final class PingModelCatalogTests: XCTestCase {
    func testScopedFileCacheCoalescesPreservesGoodListAndRejectsCorruption() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = URL(fileURLWithPath: "/bin/echo")
        let source = ModelSource()
        let cache = PingModelCatalogCache(directory: root, executable: { _ in cli }, fetch: { await source.fetch($0) })
        let ids = [UUID()]
        let empty = await cache.load(.antigravity, connections: ids, request: .cached)
        XCTAssertTrue(empty.stale)
        async let first = cache.load(.antigravity, connections: ids, request: .refresh)
        async let second = cache.load(.antigravity, connections: ids, request: .refresh)
        let pair = await [first, second]
        XCTAssertEqual(pair, Array(repeating: PingModelCatalog(["gemini-low"]), count: 2))
        let calls = await source.calls
        XCTAssertEqual(calls, 1)
        let url = root.appendingPathComponent("models-antigravity.json")
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(values[.posixPermissions] as? Int, 0o600)
        let bytes = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(ids[0].uuidString))
        let cached = await cache.load(.antigravity, connections: ids, request: .cached)
        XCTAssertEqual(cached, pair[0])
        let old = PingModelCatalogCache(directory: root, now: { Date().addingTimeInterval(901) },
                                        executable: { _ in cli }, fetch: { _ in [] })
        let expired = await old.load(.antigravity, connections: ids, request: .cached)
        XCTAssertTrue(expired.stale)
        XCTAssertEqual(expired.models, cached.models)
        let failed = await cache.load(.antigravity, connections: ids, request: .refresh)
        XCTAssertTrue(failed.stale)
        XCTAssertEqual(failed.models, cached.models)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let other = await cache.load(.antigravity, connections: [UUID()], request: .cached)
        XCTAssertTrue(other.models.isEmpty)
        try Data("bad data".utf8).write(to: url)
        let corrupt = await cache.load(.antigravity, connections: ids, request: .cached)
        XCTAssertTrue(corrupt.stale)
        XCTAssertTrue(corrupt.models.isEmpty)
    }
}
