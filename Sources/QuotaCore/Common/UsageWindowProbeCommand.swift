import Foundation

/// Fully materialized command input for the process runner. Account paths are
/// kept here only long enough to configure the child process; they are never
/// copied into `UsageWindowProbeResult` or `UsageWindowProbeState`.
public struct UsageWindowProbeCommand: Equatable, Sendable {
    package var expectedAccountEmail: String?
    package var expectedPlanType: String?
    public let executableURL: URL
    public let configuredAccountHome: URL
    public let arguments: [String]
    public let environmentOverrides: [String: String]
    /// Deliberately nil: the probe must not run in a project working directory.
    public let currentDirectoryURL: URL?
    public let metadata: UsageWindowProbeCommandMetadata

    public init(
        executableURL: URL,
        configuredAccountHome: URL,
        arguments: [String],
        environmentOverrides: [String: String],
        currentDirectoryURL: URL? = nil,
        metadata: UsageWindowProbeCommandMetadata = .default
    ) {
        self.executableURL = executableURL.standardizedFileURL
        self.configuredAccountHome = configuredAccountHome.standardizedFileURL
        self.arguments = arguments
        self.environmentOverrides = environmentOverrides
        self.currentDirectoryURL = currentDirectoryURL
        self.metadata = metadata
    }

    public var executable: URL { executableURL }
    public var environment: [String: String] { environmentOverrides }
    public var modelIdentifier: String { metadata.modelIdentifier }
    public var displayName: String { metadata.displayName }
}

/// Builds the one minimal, read-only Codex request used by the UI's manual
/// usage-window check.
public struct UsageWindowProbeCommandBuilder: Sendable {
    public static let executableName = "codex"
    public static let modelIdentifier = UsageWindowProbeCommandMetadata.modelIdentifier
    public static let displayName = "Luna Light"
    public static let minimalPrompt = "."
    public static let minimalInstructions = "Silence"

    public let metadata: UsageWindowProbeCommandMetadata

    public init(metadata: UsageWindowProbeCommandMetadata = .default) {
        self.metadata = metadata
    }

    /// Creates the exact process contract. The executable URL is supplied by
    /// an injected locator, while the selected account home is retained for
    /// the live runner's authentication-link setup.
    public func build(
        executable: URL,
        configuredAccountHome: URL
    ) -> UsageWindowProbeCommand {
        UsageWindowProbeCommand(
            executableURL: executable,
            configuredAccountHome: configuredAccountHome,
            arguments: Self.arguments.map { $0 == Self.modelIdentifier ? metadata.modelIdentifier : $0 },
            environmentOverrides: [
                "CODEX_HOME": configuredAccountHome.standardizedFileURL.path,
            ],
            currentDirectoryURL: nil,
            metadata: metadata
        )
    }

    public func build(
        executable: URL,
        home: URL
    ) -> UsageWindowProbeCommand {
        build(executable: executable, configuredAccountHome: home)
    }

    public static let arguments: [String] = [
        "exec",
        "--ephemeral",
        "--skip-git-repo-check",
        "--ignore-rules",
        "--ignore-user-config",
        "--enable",
        "skip_host_skill_discovery",
        "--disable",
        "apps",
        "--disable",
        "plugins",
        "--disable",
        "multi_agent",
        "--disable",
        "skill_search",
        "--disable",
        "shell_tool",
        "--disable",
        "unified_exec",
        "--disable",
        "sleep_tool",
        "--disable",
        "browser_use",
        "--disable",
        "browser_use_external",
        "--disable",
        "browser_use_full_cdp_access",
        "--disable",
        "computer_use",
        "--disable",
        "image_generation",
        "-c",
        "project_doc_max_bytes=0",
        "-c",
        "suppress_unstable_features_warning=true",
        "-c",
        "features.code_mode.enabled=false",
        "-c",
        "include_permissions_instructions=false",
        "-c",
        "include_apps_instructions=false",
        "-c",
        "include_collaboration_mode_instructions=false",
        "-c",
        "include_environment_context=false",
        "-c",
        "web_search=\"disabled\"",
        "--sandbox",
        "read-only",
        "--model",
        modelIdentifier,
        "-c",
        "model_reasoning_effort=\"none\"",
        "-c", "skills.include_instructions=false",
        "-c", "skills.bundled.enabled=false",
        "-c", "tools.update_plan.enabled=false",
        "-c", "tools.experimental_request_user_input.enabled=false",
        "--disable", "view_image",
        "--disable", "goals",
        "--disable", "workspace_dependencies",
        "--disable", "default_mode_request_user_input",
        "--disable", "tool_suggest",
        "--json",
        minimalPrompt,
    ]
}
