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
        guard let data = LegacyCleanupFiles(home)?.read("telemetry-connection.json")?.data else { return nil }
        return decode(data)
    }

    static func decode(_ data: Data) -> Manifest? {
        guard data.count <= 16384, let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let url = URL(string: manifest.endpoint), let token = url.path.split(separator: "/").first,
              UUID(uuidString: String(token)) != nil,
              manifest.endpoint == "http://127.0.0.1:43187/\(token)/v1/metrics" else { return nil }
        let exporters = (manifest.original["OTEL_METRICS_EXPORTER"] ?? "").split(separator: ",")
            .filter { $0 != "none" }.map(String.init)
        let expected = [
            "CLAUDE_CODE_ENABLE_TELEMETRY": "1",
            "OTEL_METRICS_EXPORTER": Set(exporters + ["otlp"]).sorted().joined(separator: ","),
            "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL": "http/json",
            "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT": manifest.endpoint,
            "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE": "cumulative",
            "OTEL_METRICS_INCLUDE_SESSION_ID": "true",
            "OTEL_METRICS_INCLUDE_ACCOUNT_UUID": "true",
            "OTEL_METRIC_EXPORT_INTERVAL": "10000"
        ]
        guard manifest.installed == expected, Set(manifest.original.keys).isSubset(of: expected.keys)
        else { return nil }
        return manifest
    }

    /// 환경 설정의 활성 연결 여부 확인
    public static func isInstalled(home: URL) -> Bool {
        guard let manifest = read(home: home),
              let data = LegacyCleanupFiles(home)?.read("settings.json")?.data,
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = settings["env"] as? [String: String] else { return false }
        return manifest.installed.allSatisfy { env[$0.key] == $0.value }
    }
}
