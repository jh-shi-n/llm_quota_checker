import CryptoKit
import Darwin
import Foundation
import QuotaCore
import QuotaInfrastructure

/// Shared by adapters for the one current agy login. Nothing here is written to the app's account cache.
public final class AntigravityLocalData: @unchecked Sendable {
    struct Scope: Equatable, Sendable {
        let email: String
        let since: Date
    }

    private let lock = NSLock()
    private let readTier: @Sendable () -> String?
    private var active: Scope?
    private var tokenReader = AntigravityTokenReader()
    private var revision = UUID()
    private var lastLogin: SHA256.Digest?
    private var cutoff = Date.distantPast
    private var cached: (email: String, tier: String?, until: Date)?

    public convenience init() {
        self.init(readTier: { try? AntigravityCLI.planTier() })
    }

    init(readTier: @escaping @Sendable () -> String?) {
        self.readTier = readTier
    }

    var scope: Scope? { lock.withLock { active } }
    var tokens: AntigravityTokenReader { lock.withLock { tokenReader } }
    var generation: UUID { lock.withLock { revision } }

    /// Don't publish results of a quota/plan request that began before a disconnect.
    func beginRead(_ email: String, generation: UUID) -> UUID? {
        lock.withLock {
            guard revision == generation else { return nil }
            if let active, active.email != email { invalidateLocked() }
            return revision
        }
    }

    @discardableResult
    func verified(_ email: String, now: Date = Date(), generation: UUID? = nil) -> Bool {
        let identity = SHA256.hash(data: Data(email.utf8))
        return lock.withLock {
            if let generation, revision != generation { return false }
            if let lastLogin, lastLogin != identity {
                cutoff = now
                tokenReader = AntigravityTokenReader()
                revision = UUID()
                if cached?.email != email { cached = nil }
            }
            lastLogin = identity
            active = Scope(email: email, since: cutoff)
            return true
        }
    }

    /// Drop readable identity and cached values. Only an in-memory fingerprint survives a
    /// transient expiry so re-verifying the same login doesn't hide its entire history.
    package func signedOut(matching expected: String? = nil, generation: UUID? = nil) {
        lock.withLock {
            if let generation, revision != generation { return }
            if let expected, active?.email != expected { return }
            invalidateLocked()
        }
    }

    private func invalidateLocked() {
        revision = UUID()
        active = nil
        cached = nil
        tokenReader = AntigravityTokenReader()
    }

    static func validTier(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.utf8.count <= 48,
              value.range(of: #"^[A-Za-z0-9][A-Za-z0-9 +._()-]*$"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }

    func plan(for email: String, now: Date = Date(), generation: UUID? = nil) -> String? {
        let (ticket, hit) = lock.withLock { (revision, cached) }
        if let generation, generation != ticket { return nil }
        if let hit, hit.email == email, hit.until > now { return hit.tier }
        let tier = Self.validTier(readTier())
        return lock.withLock {
            guard !Task.isCancelled, revision == ticket else { return nil }
            cached = (email, tier, now.addingTimeInterval(tier == nil ? 300 : 1800))
            return tier
        }
    }
}

extension AntigravityCLI {
    /// The usage command has no tier on some versions. Request only plan_tier via a session-only
    /// status line. Never send keystrokes, accept workspace trust, or edit the user's settings.
    static func planTier() throws -> String? {
        let workspace = try AppPaths.temporaryWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let output = workspace.appendingPathComponent("tier")
        let path = "'" + output.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = "/usr/bin/plutil -extract plan_tier raw - > \(path).tmp && /bin/mv \(path).tmp \(path)"
        let settings = try JSONSerialization.data(withJSONObject: ["statusLine": [
            "type": "command", "command": command, "enabled": true, "stack_with_default": true
        ]])
        let process = try process(["--settings", String(decoding: settings, as: UTF8.self)], workspace: workspace)
        var master: Int32 = -1, slave: Int32 = -1
        var dimensions = winsize(ws_row: 36, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &dimensions) == 0 else { return nil }
        let reader = FileHandle(fileDescriptor: master, closeOnDealloc: true)
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = terminal
        process.environment?["TERM"] = "xterm-256color"
        try Task.checkCancellation()
        try process.run()
        let group = ProcessGroupTermination.group(of: process)
        defer { ProcessGroupTermination.terminate(process, group: group, until: Date().addingTimeInterval(0.4)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let running = process.isRunning
            ProcessGroupTermination.drain(reader, limit: 65_536) { _ in }
            if let data = try? Data(contentsOf: output), data.count <= 128,
               let tier = AntigravityLocalData.validTier(String(data: data, encoding: .utf8)) {
                return tier
            }
            if !running { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }
}
