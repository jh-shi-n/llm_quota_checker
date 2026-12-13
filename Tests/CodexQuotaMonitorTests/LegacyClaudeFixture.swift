@testable import QuotaCore
@testable import QuotaInfrastructure
@testable import ProviderClaude
// Reproduce legacy on-disk installations in isolated fixtures only.
import Darwin
import Foundation

extension ClaudeQuotaSnapshot {
    /// 인증을 확인한 수집값만 0600·원자적 교체로 저장, 빈 초기 응답은 쓰기 생략
    static func capture(input: Data, home: URL, cli: ClaudeCLI = ClaudeCLI(), now: Date = Date()) throws {
        guard input.count <= 1_048_576, let payload = try JSONSerialization.jsonObject(with: input) as? [String: Any],
              ((payload["rate_limits"] as? [String: Any])?.isEmpty == false || payload["model"] is [String: Any]) else { return }
        let directory = directory(home: home)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = Darwin.open(directory.appendingPathComponent("capture.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw ClaudeQuotaError.invalidData }
        defer { Darwin.close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { flock(lock, LOCK_UN) }
        let authentication = try cli.authentication(home: home)
        guard authentication.supportsQuota else { throw ClaudeQuotaError.unsupportedAccount }
        guard let sessionID = payload["session_id"] as? String, UUID(uuidString: sessionID) != nil else { throw ClaudeQuotaError.invalidData }
        let binding = directory.appendingPathComponent("session-" + sessionID + ".json")
        if FileManager.default.fileExists(atPath: binding.path) {
            guard let bound = try? JSONDecoder().decode(String.self, from: Data(contentsOf: binding)), bound == authentication.identity else { return }
        } else {
            try JSONEncoder().encode(authentication.identity).write(to: binding, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: binding.path)
        }
        try ClaudeSessionMetadata.write(payload: payload, identity: authentication.identity, sessionID: sessionID, home: home, now: now)
        let previous = try? read(home: home)
        guard let snapshot = try merging(input: input, identity: authentication.identity, previous: previous, now: now) else { return }
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file(home: home), options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(home: home).path)
    }
}

extension ClaudeSessionMetadata {
    /// 공식 model.id와 effort.level의 허용 문자열만 원자적으로 저장
    static func write(payload: [String: Any], identity: String, sessionID: String, home: URL, now: Date) throws {
        guard let raw = (payload["model"] as? [String: Any])?["id"] as? String,
              SessionActivityMetadataSanitizer.modelIdentifier(raw) != nil,
              let file = file(home: home, sessionID: sessionID) else { return }
        let effort = SessionActivityMetadataSanitizer.reasoningEffort((payload["effort"] as? [String: Any])?["level"] as? String)
        let value = Self(identity: identity, model: raw, effort: effort, observedAt: now)
        try JSONEncoder().encode(value).write(to: file, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

extension ClaudeStatusLineConnection {
    static func install(home: URL, appExecutable: URL, cliExecutable: URL) throws {
        try install(home: home, appExecutable: appExecutable, cliExecutable: cliExecutable, willWriteSettings: {})
    }

    /// 설정 변경 경합을 재현할 수 있는 설치 트랜잭션 경계
    static func install(home: URL, appExecutable: URL, cliExecutable: URL, willWriteSettings: () throws -> Void) throws {
        let manager = FileManager.default
        let settingsURL = home.appendingPathComponent("settings.json")
        let originalData = try? Data(contentsOf: settingsURL)
        let object = try originalData.map { try JSONSerialization.jsonObject(with: $0) } ?? [:]
        guard var settings = object as? [String: Any] else { throw ClaudeQuotaError.invalidData }
        let directory = ClaudeQuotaSnapshot.directory(home: home)
        let manifestURL = directory.appendingPathComponent("connection.json")
        let oldManifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        if let oldManifest {
            guard let status = settings["statusLine"],
                  try JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]) == oldManifest.installed
            else { throw ClaudeQuotaError.settingsChanged }
        }
        let original: Data?
        if let oldManifest { original = oldManifest.original }
        else {
            original = try settings["statusLine"].map {
                try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
            }
        }
        let oldStatus = try original.map { try JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        if settings["statusLine"] != nil && oldManifest == nil {
            guard let current = settings["statusLine"] as? [String: Any],
                  current["type"] as? String == "command", current["command"] is String else { throw ClaudeQuotaError.invalidData }
        }
        let oldCommand = oldStatus?["command"] as? String
        guard oldManifest != nil || oldCommand != shellQuote(script(home: home).path) else { throw ClaudeQuotaError.settingsChanged }
        var installed = oldStatus ?? [:]
        installed["type"] = "command"
        installed["command"] = shellQuote(script(home: home).path)
        let manifest = Manifest(original: original,
            installed: try JSONSerialization.data(withJSONObject: installed, options: [.sortedKeys]),
            settingsExisted: oldManifest?.settingsExisted ?? (originalData != nil), appExecutable: appExecutable.path)
        let body = """
        #!/bin/sh
        # 목적: 앱 수집 실패와 무관한 기존 Claude 상태 표시줄 보존
        quota_input=$(/usr/bin/mktemp -t claude-quota-input) || exit 0
        trap '/bin/rm -f "$quota_input"' EXIT HUP INT TERM
        /bin/cat > "$quota_input"
        \(oldCommand.map { "/bin/sh -c " + shellQuote($0) + " < \"$quota_input\"" } ?? "/usr/bin/printf 'Claude\\n'")
        if [ -x \(shellQuote(appExecutable.path)) ]; then
          exec 3< "$quota_input"
          \(shellQuote(appExecutable.path)) --claude-quota-capture \(shellQuote(home.path)) \(shellQuote(cliExecutable.path)) <&3 >/dev/null 2>&1 &
        fi
        exit 0
        """
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let priorScript = try? Data(contentsOf: script(home: home))
        let priorManifest = try? Data(contentsOf: manifestURL)
        do {
            try Data(body.utf8).write(to: script(home: home), options: [.atomic])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script(home: home).path)
            try JSONEncoder().encode(manifest).write(to: manifestURL, options: [.atomic])
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
            try willWriteSettings()
            guard (try? Data(contentsOf: settingsURL)) == originalData else { throw ClaudeQuotaError.settingsChanged }
            settings["statusLine"] = installed
            try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: [.atomic])
        } catch {
            if let priorScript { try? priorScript.write(to: script(home: home), options: [.atomic]) }
            else { try? manager.removeItem(at: script(home: home)) }
            if let priorManifest { try? priorManifest.write(to: manifestURL, options: [.atomic]) }
            else { try? manager.removeItem(at: manifestURL) }
            throw error
        }
    }
}

extension ClaudeTelemetryConnection {
    /// 기존 OTLP 목적지 변경을 거절하고 공식 메트릭만 로컬 앱에 연결
    static func install(home: URL, endpoint: URL) throws {
        let settingsURL = home.appendingPathComponent("settings.json")
        let before = try? Data(contentsOf: settingsURL)
        let object = try before.map { try JSONSerialization.jsonObject(with: $0) } ?? [:]
        guard var settings = object as? [String: Any] else { throw ClaudeQuotaError.invalidData }
        guard settings["env"] == nil || settings["env"] is [String: String] else { throw ClaudeQuotaError.invalidData }
        let hadEnv = settings["env"] != nil
        var env = settings["env"] as? [String: String] ?? [:]
        if let prior = read(home: home) {
            guard prior.installed.allSatisfy({ env[$0.key] == $0.value }) else { throw ClaudeQuotaError.settingsChanged }
        } else if env["OTEL_EXPORTER_OTLP_METRICS_ENDPOINT"] != nil
            || (env["OTEL_METRICS_EXPORTER"]?.split(separator: ",").contains("otlp") == true) {
            throw ClaudeQuotaError.telemetryConflict
        }
        let exporters = Set((env["OTEL_METRICS_EXPORTER"] ?? "").split(separator: ",").map(String.init).filter { $0 != "none" }).union(["otlp"]).sorted().joined(separator: ",")
        let installed = ["CLAUDE_CODE_ENABLE_TELEMETRY":"1", "OTEL_METRICS_EXPORTER":exporters,
            "OTEL_EXPORTER_OTLP_METRICS_PROTOCOL":"http/json", "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT":endpoint.absoluteString,
            "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE":"cumulative", "OTEL_METRICS_INCLUDE_SESSION_ID":"true",
            "OTEL_METRICS_INCLUDE_ACCOUNT_UUID":"true", "OTEL_METRIC_EXPORT_INTERVAL":"10000"]
        let original = read(home: home)?.original ?? env.filter { installed[$0.key] != nil }
        for (key, value) in installed { env[key] = value }
        settings["env"] = env
        let prior = read(home: home)
        let manifest = Manifest(endpoint: endpoint.absoluteString, original: original, installed: installed,
            originalEnvPresent: prior?.originalEnvPresent ?? hadEnv, settingsExisted: prior?.settingsExisted ?? (before != nil))
        let folder = ClaudeQuotaSnapshot.directory(home: home)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let previous = try? Data(contentsOf: file(home: home))
        do {
            try JSONEncoder().encode(manifest).write(to: file(home: home), options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file(home: home).path)
            guard (try? Data(contentsOf: settingsURL)) == before else { throw ClaudeQuotaError.settingsChanged }
            try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: settingsURL, options: [.atomic])
        } catch {
            if let previous { try? previous.write(to: file(home: home), options: [.atomic]) }
            else { try? FileManager.default.removeItem(at: file(home: home)) }
            throw error
        }
    }
}
