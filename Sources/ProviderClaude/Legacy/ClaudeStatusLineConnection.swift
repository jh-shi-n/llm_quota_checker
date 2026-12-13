import QuotaCore
import QuotaInfrastructure
// 기존 수집 설정 확인 및 사용자 승인 후 복원
import Foundation

/// 사용자 수정 감지용 원본·설치값의 별도 보관
public enum ClaudeStatusLineConnection {
    struct Manifest: Codable {
        let original: Data?
        let installed: Data
        let settingsExisted: Bool
        let appExecutable: String?
    }

    /// 선택 폴더의 기존 명령을 보존하는 고정 shim 경로 반환
    public static func script(home: URL) -> URL {
        ClaudeQuotaSnapshot.directory(home: home).appendingPathComponent("statusline.sh")
    }

    /// 앱 수집 연결이 현재 설정값과 일치하는지 확인
    public static func isInstalled(home: URL) -> Bool {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("settings.json")),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = settings["statusLine"] as? [String: Any],
              let command = status["command"] as? String else { return false }
        return command == shellQuote(script(home: home).path)
    }

    /// 앱 이동·삭제·개발 빌드 정리로 수집 실행 경로가 끊긴 상태 판별
    public static func needsRepair(home: URL) -> Bool {
        guard isInstalled(home: home) else { return false }
        let file = ClaudeQuotaSnapshot.directory(home: home).appendingPathComponent("connection.json")
        guard let data = try? Data(contentsOf: file),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let executable = manifest.appExecutable,
              FileManager.default.isExecutableFile(atPath: script(home: home).path) else { return true }
        var directory = ObjCBool(false)
        return !FileManager.default.fileExists(atPath: executable, isDirectory: &directory)
            || directory.boolValue || !FileManager.default.isExecutableFile(atPath: executable)
    }

    /// 셸 인자 내부의 공백·따옴표·명령 치환을 리터럴로 보존
    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }

    static func canRestore(home: URL) -> Bool {
        let url = ClaudeQuotaSnapshot.directory(home: home).appendingPathComponent("connection.json")
        guard isInstalled(home: home),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let settingsData = try? Data(contentsOf: home.appendingPathComponent("settings.json")),
              let settings = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
              let status = settings["statusLine"] as? [String: Any],
              (try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys])) == manifest.installed
        else { return false }
        if let original = manifest.original { return (try? JSONSerialization.jsonObject(with: original)) != nil }
        return true
    }

    /// 설치 후 사용자가 수정한 값은 덮어쓰지 않는 원본 상태 표시줄 복원
    public static func remove(home: URL) throws {
        let settingsURL = home.appendingPathComponent("settings.json")
        let manifestURL = ClaudeQuotaSnapshot.directory(home: home).appendingPathComponent("connection.json")
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        let before = try Data(contentsOf: settingsURL)
        guard var settings = try JSONSerialization.jsonObject(with: before) as? [String: Any],
              let current = settings["statusLine"],
              try JSONSerialization.data(withJSONObject: current, options: [.sortedKeys]) == manifest.installed
        else { throw ClaudeQuotaError.settingsChanged }
        settings["statusLine"] = try manifest.original.map { try JSONSerialization.jsonObject(with: $0) }
        guard try Data(contentsOf: settingsURL) == before else { throw ClaudeQuotaError.settingsChanged }
        if settings.isEmpty && !manifest.settingsExisted {
            try FileManager.default.removeItem(at: settingsURL)
        } else {
            try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: [.atomic])
        }
        try FileManager.default.removeItem(at: manifestURL)
        if FileManager.default.fileExists(atPath: script(home: home).path) {
            try FileManager.default.removeItem(at: script(home: home))
        }
    }
}
