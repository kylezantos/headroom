import Foundation

/// Where one Devin CLI account's state lives. The built-in account reads the same default
/// home a plain Terminal `devin` uses (`~/.local/share/devin/credentials.toml`); an extra
/// account reads only the four Headroom-owned XDG folders under its own root.
public enum DevinAccountHome: Sendable, Hashable {
    case builtIn
    /// `root` holds `data`, `config`, `cache` and `state`.
    case isolated(root: String)

    /// The XDG values the child gets, keyed by variable name. Empty for the built-in account,
    /// whose four variables are unset instead.
    public var xdgValues: [String: String] {
        guard case .isolated(let root) = self else { return [:] }
        let base = URL(fileURLWithPath: root, isDirectory: true)
        return [
            "XDG_DATA_HOME": base.appendingPathComponent("data", isDirectory: true).path,
            "XDG_CONFIG_HOME": base.appendingPathComponent("config", isDirectory: true).path,
            "XDG_CACHE_HOME": base.appendingPathComponent("cache", isDirectory: true).path,
            "XDG_STATE_HOME": base.appendingPathComponent("state", isDirectory: true).path,
        ]
    }
}

/// The official Devin CLI (`devin`): where to find it, and the one environment rule every
/// spawn and the Terminal sign-in script share.
public enum DevinCLI {
    public static let executableName = "devin"
    public static let installationURL = URL(string: "https://docs.devin.ai/cli")!

    /// Every inherited variable with this prefix is cleared, because it can select a different
    /// API server, session store, model or token (`DEVIN_API_URL`, `DEVIN_SESSIONS_DIR`,
    /// `DEVIN_REMOTE_AUTH_TOKEN`, …).
    public static let clearedVariablePrefix = "DEVIN_"

    /// Set for an extra account, unset for the built-in one.
    public static let xdgVariables = ["XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"]

    static let loginArguments = ["auth", "login", "--process-model", "in-process"]
    static let logoutArguments = ["auth", "logout", "--process-model", "in-process"]

    public static func resolveExecutable() -> String? {
        CLIExecutableResolver.resolve(named: executableName, fallbackPaths: fallbackPaths)
    }

    static var fallbackPaths: [String] {
        [
            "/opt/homebrew/bin/devin",
            "/usr/local/bin/devin",
            "\(NSHomeDirectory())/.local/bin/devin",
        ]
    }

    /// The child environment for one account: the inherited environment with every `DEVIN_*`
    /// and XDG variable removed, then only the account's own XDG values (none for the built-in
    /// account) and the login-shell PATH set.
    public static func environment(
        inherited: [String: String],
        home: DevinAccountHome,
        loginPath: String
    ) -> [String: String] {
        var result = inherited.filter { key, _ in
            !key.hasPrefix(clearedVariablePrefix) && !xdgVariables.contains(key)
        }
        home.xdgValues.forEach { result[$0.key] = $0.value }
        result["PATH"] = loginPath
        return result
    }

    /// The same environment rule as zsh lines, for the Terminal sign-in script, so the script
    /// can never drift from the probe.
    public static func shellEnvironmentLines(for home: DevinAccountHome) -> [String] {
        var lines = [
            "for name in ${(k)parameters[(I)\(clearedVariablePrefix)*]}; do unset \"$name\"; done",
            "unset \(xdgVariables.joined(separator: " "))",
        ]
        lines += xdgVariables.compactMap { name in
            home.xdgValues[name].map { "export \(name)=\(shellQuoted($0))" }
        }
        return lines
    }

    /// A Headroom-owned folder outside any git repo so interactive `/usage` probes never
    /// scan or trust a user workspace.
    public static var defaultWorkingDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Headroom/DevinProbe", isDirectory: true)
    }

    /// The probe folder's own Devin project config (`.devin/config.json`). The CLI documents
    /// `read_config_from` as a project setting that outranks the user config, and imports MCP
    /// servers, rules and skills from other tools' files by default (Claude Code, Cursor,
    /// Windsurf, OpenCode, Zed and others). Turning every import off here keeps those MCP
    /// servers from starting on each `/usage` read: 3000.17.20 started 12 of the owner's
    /// imported servers per launch without it and none with it (2026-12-17). It lives only in
    /// Headroom's probe folder, so it applies to probe launches and nothing else; the user's
    /// own Devin config is never read, written or overridden. `cloud` is user-only in the
    /// CLI's reference, so it cannot be set here.
    static let probeProjectConfig = """
    {
      "read_config_from": {
        "agents_standard": false,
        "claude": false,
        "codex": false,
        "copilot": false,
        "cursor": false,
        "kiro": false,
        "opencode": false,
        "windsurf": false,
        "zed": false
      }
    }

    """

    /// Creates the owner-only probe folder and writes `probeProjectConfig` into it when the
    /// file is missing or differs. Throws when either cannot be made, so no probe launches
    /// without it.
    static func ensureProbeWorkspace(at path: String) throws {
        let fileManager = FileManager.default
        let owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: owner)
        try fileManager.setAttributes(owner, ofItemAtPath: path)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent(".devin", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: owner)
        try fileManager.setAttributes(owner, ofItemAtPath: directory.path)
        let file = directory.appendingPathComponent("config.json")
        let contents = Data(probeProjectConfig.utf8)
        if (try? Data(contentsOf: file)) != contents {
            try contents.write(to: file, options: .atomic)
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public static func manualLoginCommand(
        executablePath: String,
        home: DevinAccountHome = .builtIn,
        purpose: SetupHandoffPurpose = .setup
    ) -> String {
        let executable = shellQuoted(executablePath)
        let login = ([executable] + loginArguments).joined(separator: " ")
        let commands = purpose == .reset
            ? "{ \(([executable] + logoutArguments).joined(separator: " ")); \(login); }"
            : login
        let routing = shellEnvironmentLines(for: home).joined(separator: "; ")
        return "zsh -c \(shellQuoted("(\(routing); \(commands))"))"
    }

    /// Terminal sign-in script for one Devin account. Ends with `devin auth login`'s own exit
    /// status so `SetupCompletionCommand.wrap` records whether sign-in succeeded.
    public static func loginScript(
        executablePath: String?,
        home: DevinAccountHome = .builtIn,
        purpose: SetupHandoffPurpose = .setup,
        completionMarker: SetupCompletionMarker? = nil
    ) -> String {
        let guidance: [String]
        switch (purpose, home) {
        case (.reset, .builtIn):
            guidance = ["This signs out and signs back in for your default Devin CLI setup on this Mac."]
        case (.reset, .isolated):
            guidance = ["This signs out and signs back in for this separate Devin account only."]
        case (_, .builtIn):
            guidance = ["This signs in to your default Devin CLI setup on this Mac."]
        case (_, .isolated):
            guidance = [
                "Sign in with the Devin account you want to add. This login is kept",
                "separate from your default Devin CLI setup.",
            ]
        }

        let introduction = (
            [
                "#!/bin/zsh",
                "clear",
                "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"",
            ]
            + shellEnvironmentLines(for: home)
            + ["echo \"Headroom is opening the official Devin CLI sign-in.\""]
            + guidance.map { "echo \"\($0)\"" }
            + [
                "echo \"Finish sign-in in your browser or this window, then return to Headroom.\"",
                "echo \"Headroom never receives your password or sign-in details.\"",
                "echo",
            ]
        ).joined(separator: "\n")

        guard let executablePath else {
            return introduction + "\n" + """
            echo "Devin CLI was not found. Install it from \(installationURL.absoluteString)"
            echo "then reopen Headroom and sign in again."
            echo
            echo "Press any key to close this window."
            read -k 1
            exit 127
            """
        }

        let executable = shellQuoted(executablePath)
        let login = ([executable] + loginArguments).joined(separator: " ")
        let invocation: String
        if purpose == .reset {
            let logout = ([executable] + logoutArguments).joined(separator: " ")
            invocation = "{ \(logout) || true; \(login); }"
        } else {
            invocation = login
        }
        let launch = completionMarker.map {
            SetupCompletionCommand.wrap(invocation, marker: $0, mode: .standard)
        } ?? invocation

        return introduction + "\n" + """
        if [[ ! -x \(executable) ]]; then
          echo "The Devin CLI moved or is no longer executable. Reopen Headroom and try again."
          echo
          echo "Press any key to close this window."
          read -k 1
          exit 127
        fi
        \(launch)
        """
    }

    static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
