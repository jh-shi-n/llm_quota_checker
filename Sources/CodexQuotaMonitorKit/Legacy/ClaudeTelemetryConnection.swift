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
        return try? JSONDecoder().decode(Manifest.self, from: data)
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
