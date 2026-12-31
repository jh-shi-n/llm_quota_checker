import Foundation
import XCTest
@testable import QuotaCore
@testable import QuotaInfrastructure

final class LocalUsageHistoryTests: XCTestCase, @unchecked Sendable {
    func testSwitchGapRestartAndRemovalNeverContinuePreviousOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = AppDatabase(url: root.appendingPathComponent("app.sqlite"))
        let connection = Connection(folderPath: root.path, provider: .claude)
        let slots = [Slot(index: 1, connection: connection)]
        db.configure(slots: slots)
        let config = AccountConfig(id: "C1", home: root, position: .left, provider: .claude, connectionID: connection.id)
        let history = LocalUsageHistory(database: db)
        let start = Date()
        @Sendable func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        for (owner, seconds) in [("A", 0), ("A", 60), ("B", 100), ("B", 160), ("A", 200)] {
            _ = try await history.observe(config, identity: owner, now: at(Double(seconds)))
        }
        let a = try await history.observe(config, identity: "A", now: at(300))
        XCTAssertEqual(a.attribution(at: at(-1)), .unknown)
        XCTAssertEqual(a.attribution(at: at(30)), .current)
        XCTAssertEqual(a.attribution(at: at(80)), .unknown)
        XCTAssertEqual(a.attribution(at: at(120)), .other)
        XCTAssertEqual(a.attribution(at: at(230)), .current)
        XCTAssertEqual(a.attribution(at: at(30), through: at(230)), .unknown)
        let gap = try await history.observe(config, identity: "A", now: at(1201))
        XCTAssertEqual(gap.attribution(at: at(800)), .unknown)
        await history.interrupt(config)
        _ = try await history.observe(config, identity: "A", now: at(1210))
        let resumed = try await history.observe(config, identity: "A", now: at(1220))
        XCTAssertEqual(resumed.attribution(at: at(1205)), .unknown)
        let restart = LocalUsageHistory(database: db)
        let after = try await restart.observe(config, identity: "A", now: at(1300))
        XCTAssertEqual(after.attribution(at: at(1215)), .current)
        XCTAssertEqual(after.attribution(at: at(1260)), .unknown)
        XCTAssertEqual(after.attribution(at: at(120)), .other)
        let reversed = try await restart.observe(config, identity: "B", now: at(1212))
        XCTAssertEqual(reversed.attribution(at: at(30)), .other)
        XCTAssertEqual(reversed.attribution(at: at(1215)), .unknown)
        let recovered = LocalUsageHistory(database: db)
        _ = try await recovered.observe(config, identity: "B", now: at(1250))
        _ = try await recovered.observe(config, identity: "B", now: at(1301))
        let next = try await recovered.observe(config, identity: "B", now: at(1305))
        XCTAssertEqual(next.attribution(at: at(1270)), .unknown)
        XCTAssertEqual(next.attribution(at: at(1302)), .current)
        db.configure(slots: [])
        try SQLitePingHistoryStore(database: db).prune(keeping: [])
        do {
            _ = try await restart.observe(config, identity: "A", now: at(1310))
            XCTFail("Removed connection accepted")
        } catch is CancellationError {}
        db.configure(slots: slots)
        let cleared = try await restart.observe(config, identity: "A", now: at(1320))
        XCTAssertEqual(cleared.attribution(at: at(30)), .unknown)
    }
}
