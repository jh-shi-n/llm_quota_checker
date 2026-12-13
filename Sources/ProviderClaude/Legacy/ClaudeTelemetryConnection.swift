import QuotaCore
import QuotaInfrastructure
// 기존 수집 설정 확인 및 사용자 승인 후 복원
import Foundation

/// 지정한 토큰 수집 키만 보관하고 다른 CLI 설정 보존
public enum ClaudeTelemetryConnection {
    struct Manifest: Codable {
        let endpoint: String
        let original: [String: String]
        let installed: [String: String]
        let originalEnvPresent: Bool?
        let settingsExisted: Bool?
    }

    /// 폴더별 수집 설정 백업 경로
    static func file(home: URL) -> URL { ClaudeQuotaSnapshot.directory(home: home).appendingPathComponent("telemetry-connection.json") }

    /// 원본 설정·수집 경로의 정상 백업 복원
    static func read(home: URL) -> Manifest? {
        guard let data = try? Data(contentsOf: file(home: home)), data.count <= 16384 else { return nil }
        let allowed: Set<String> = [
            "CLAUDE_CODE_ENABLE_TELEMETRY", "OTEL_METRICS_EXPORTER", "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL",
            "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE",
            "OTEL_METRICS_INCLUDE_SESSION_ID", "OTEL_METRICS_INCLUDE_ACCOUNT_UUID", "OTEL_METRIC_EXPORT_INTERVAL"
        ]
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              !manifest.endpoint.isEmpty, manifest.installed["OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"] == manifest.endpoint,
              Set(manifest.installed.keys).isSubset(of: allowed),
              Set(manifest.original.keys).isSubset(of: allowed) else { return nil }
        return manifest
    }

    /// 환경 설정의 활성 연결 여부 확인
    public static func isInstalled(home: URL) -> Bool {
        guard let manifest = read(home: home),
              let data = try? Data(contentsOf: home.appendingPathComponent("settings.json")),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = settings["env"] as? [String: String] else { return false }
        return manifest.installed.allSatisfy { env[$0.key] == $0.value }
    }

    /// 사용자가 변경한 키는 덮어쓰지 않는 설치 환경 복원
    public static func remove(home: URL) throws {
        guard let manifest = read(home: home) else { throw ClaudeQuotaError.invalidData }
        let file = home.appendingPathComponent("settings.json")
        let before = try Data(contentsOf: file)
        guard var settings = try JSONSerialization.jsonObject(with: before) as? [String: Any],
              var env = settings["env"] as? [String: String],
              manifest.installed.allSatisfy({ env[$0.key] == $0.value }) else { throw ClaudeQuotaError.settingsChanged }
        for key in manifest.installed.keys { env[key] = manifest.original[key] }
        settings["env"] = env.isEmpty && manifest.originalEnvPresent != true ? nil : env
        guard try Data(contentsOf: file) == before else { throw ClaudeQuotaError.settingsChanged }
        if settings.isEmpty && manifest.settingsExisted == false { try FileManager.default.removeItem(at: file) }
        else { try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: [.atomic]) }
        try FileManager.default.removeItem(at: Self.file(home: home))
    }
}
