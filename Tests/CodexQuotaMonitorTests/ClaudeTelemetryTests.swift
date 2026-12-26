@testable import QuotaInfrastructure
@testable import ProviderClaude
import Foundation
import XCTest

@MainActor
final class ClaudeTelemetryTests: XCTestCase {
    /// 별도 폴더를 사용하는 테스트 상태 초기화
    private func home() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(".claude-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    func testConnectionPreservesOtherSettingsAndRestores() throws {
        let home = try home()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("settings.json")
        let original: [String: Any] = ["env":["CUSTOM":"fixture", "OTEL_METRICS_EXPORTER":"console"], "statusLine":["type":"command","command":"cat"]]
        try JSONSerialization.data(withJSONObject: original).write(to: file)
        try ClaudeTelemetryConnection.install(home: home, endpoint: URL(string: "http://127.0.0.1:43187/2DCA49D6-6575-4CF4-9FB9-035711DC3401/v1/metrics")!)
        XCTAssertTrue(ClaudeTelemetryConnection.isInstalled(home: home))
        let settings = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual((settings["env"] as? [String: String])?["OTEL_METRICS_EXPORTER"], "console,otlp")
        try XCTUnwrap(LegacyCleanup(home: home)).apply(approved: true)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary, original as NSDictionary)
    }
}
