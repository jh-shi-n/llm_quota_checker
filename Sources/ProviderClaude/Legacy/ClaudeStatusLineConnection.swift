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
        guard let data = LegacyCleanupFiles(home)?.read("settings.json")?.data,
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = settings["statusLine"] as? [String: Any],
              let command = status["command"] as? String else { return false }
        return command == shellQuote(script(home: home).path)
    }

    /// 앱 이동·삭제·개발 빌드 정리로 수집 실행 경로가 끊긴 상태 판별
    public static func needsRepair(home: URL) -> Bool {
        guard isInstalled(home: home) else { return false }
        guard let data = LegacyCleanupFiles(home)?.read("connection.json")?.data,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              let executable = manifest.appExecutable,
              FileManager.default.isExecutableFile(atPath: script(home: home).path) else { return true }
        var directory = ObjCBool(false)
        return !FileManager.default.fileExists(atPath: executable, isDirectory: &directory)
            || directory.boolValue || !FileManager.default.isExecutableFile(atPath: executable)
    }

    /// 셸 인자 내부의 공백·따옴표·명령 치환을 리터럴로 보존
    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }

    static func original(_ manifest: Manifest, current: [String: Any], home: URL) throws -> [String: Any]? {
        let command = shellQuote(script(home: home).path)
        var original: [String: Any]?
        if let data = manifest.original {
            guard let status = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  status["type"] as? String == "command", let old = status["command"] as? String,
                  old != command else { throw ClaudeQuotaError.settingsChanged }
            original = status
        }
        var expected = original ?? [:]
        expected["type"] = "command"
        expected["command"] = command
        guard try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys]) == manifest.installed,
              try JSONSerialization.data(withJSONObject: current, options: [.sortedKeys]) == manifest.installed
        else { throw ClaudeQuotaError.settingsChanged }
        return original
    }

    /// The old manifest omitted the CLI path. Accept only a single literal absolute path in that position.
    static func matchesScript(_ data: Data, home: URL, executable: String?, oldCommand: String?) -> Bool {
        guard let executable, executable.hasPrefix("/"), let text = String(data: data, encoding: .utf8) else { return false }
        let prefix = """
        #!/bin/sh
        # 목적: 앱 수집 실패와 무관한 기존 Claude 상태 표시줄 보존
        quota_input=$(/usr/bin/mktemp -t claude-quota-input) || exit 0
        trap '/bin/rm -f "$quota_input"' EXIT HUP INT TERM
        /bin/cat > "$quota_input"
        \(oldCommand.map { "/bin/sh -c " + shellQuote($0) + " < \"$quota_input\"" } ?? "/usr/bin/printf 'Claude\\n'")
        if [ -x \(shellQuote(executable)) ]; then
          exec 3< "$quota_input"
          \(shellQuote(executable)) --claude-quota-capture \(shellQuote(home.path))
        """ + " "
        let suffix = " <&3 >/dev/null 2>&1 &\nfi\nexit 0"
        guard text.hasPrefix(prefix), text.hasSuffix(suffix) else { return false }
        let quoted = String(text.dropFirst(prefix.count).dropLast(suffix.count))
        let path = String(quoted.dropFirst().dropLast()).replacingOccurrences(of: "'\"'\"'", with: "'")
        return path.hasPrefix("/") && path.hasSuffix("/claude") && !path.contains("\n")
            && data == Data((prefix + shellQuote(path) + suffix).utf8)
    }
}
