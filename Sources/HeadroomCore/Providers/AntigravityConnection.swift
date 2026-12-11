import Foundation

/// The official Antigravity CLI's sign-in handoff. `agy acp --login` is the CLI's own
/// documented terminal sign-in ("Log in with Google interactively, then exit"), so its exit
/// is the completion signal. Headroom observes only the wrapper's redaction-safe exit marker
/// and never reads or copies the stored sign-in.
///
/// An extra account signs in with `--gemini-dir` pointed at its own home and both file-storage
/// variables exported (`AntigravityAccountHome.fileStorageVariables`), so `agy` writes a file
/// token there and never touches the Keychain entry the built-in account reads. Without those
/// variables the same command overwrites the Keychain login, so the extra-account script
/// exports them before anything else and the command never runs without them.
public extension AntigravityCLI {
    static let loginArguments = ["acp", "--login"]
    static let loginCommand = "agy acp --login"
    static let installationURL = URL(string: "https://antigravity.google/docs/getting-started/")!

    /// The sign-in arguments for one account. The built-in account keeps the plain login.
    static func loginArguments(for home: AntigravityAccountHome) -> [String] {
        guard let geminiDirectory = home.geminiDirectory else { return loginArguments }
        return [
            "acp",
            "--gemini-dir", geminiDirectory,
            "--app-data-dir", AntigravityAccountHome.loginAppDataDirectory,
            "--login",
        ]
    }

    static func manualLoginCommand(executablePath: String, home: AntigravityAccountHome = .builtIn) -> String {
        let invocation = ([executablePath] + loginArguments(for: home)).map(shellQuoted).joined(separator: " ")
        guard case .isolated = home else {
            return ([shellQuoted(executablePath)] + loginArguments).joined(separator: " ")
        }
        let variables = AntigravityAccountHome.fileStorageVariables.keys.sorted()
            .map { "\($0)=\(AntigravityAccountHome.fileStorageVariables[$0]!)" }
        return "env " + variables.joined(separator: " ") + " " + invocation
    }

    static func loginScript(
        executablePath: String?,
        home: AntigravityAccountHome = .builtIn,
        completionMarker: SetupCompletionMarker? = nil
    ) -> String {
        let introduction = """
        #!/bin/zsh
        clear
        export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
        echo "Headroom is opening the official Antigravity CLI sign-in."
        echo "Sign in with Google in the browser or follow the steps in this window, then return to Headroom."
        echo "Headroom never receives your password or sign-in details."
        echo
        """

        guard let executablePath else {
            return introduction + "\n" + """
            echo "Antigravity CLI was not found. Install it from \(installationURL.absoluteString)"
            echo "then run: \(loginCommand)"
            echo
            echo "Press any key to close this window."
            read -k 1
            exit 127
            """
        }

        let executable = shellQuoted(executablePath)
        let invocation: String
        let routing: String
        switch home {
        case .builtIn:
            invocation = ([executable] + loginArguments).joined(separator: " ")
            routing = ""
        case .isolated:
            invocation = ([executable] + loginArguments(for: home).map(shellQuoted)).joined(separator: " ")
            let exports = AntigravityAccountHome.fileStorageVariables.keys.sorted()
                .map { "export \($0)=\(shellQuoted(AntigravityAccountHome.fileStorageVariables[$0]!))" }
            let checks = AntigravityAccountHome.fileStorageVariables.keys.sorted()
                .map { "[[ \"${\($0)}\" == \"1\" ]] || exit 78" }
            // The file-storage switches come first and are checked before the login runs: without
            // them this sign-in would replace the Keychain login the main account reads.
            routing = (exports + checks).joined(separator: "\n") + "\n"
                + "echo \"This adds another Google account to Headroom. Your main Antigravity sign-in is not changed.\"\n"
                + "echo \"If the page shows an authorization code, paste it here and press Return.\"\n"
                + "echo\n"
        }
        let launch = completionMarker.map {
            SetupCompletionCommand.wrap(invocation, marker: $0, mode: .standard)
        } ?? "exec \(invocation)"
        return introduction + "\n" + """
        if [[ ! -x \(executable) ]]; then
          echo "The Antigravity CLI moved or can’t be opened. Reopen Headroom and try again."
          echo
          echo "Press any key to close this window."
          read -k 1
          exit 127
        fi
        \(routing)\(launch)
        """
    }

    private static func shellQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

// MARK: - Add Account version gate

/// What staging an extra account's sign-in decides from one `agy --version` read, before any
/// Terminal opens.
public enum AntigravityAddAccountSupport: Sendable, Equatable {
    case supported
    /// Below `AntigravityCLI.addAccountMinimumVersion`: the sign-in may ignore the file-storage
    /// switches and overwrite the Keychain login the built-in account reads, so staging refuses.
    case tooOld
    /// The version could not be read. Every `agy` that predates the floor prints a bare version,
    /// so only a newer client's format change lands here; like OpenCode, that stages rather than
    /// locking everyone out of Add Account.
    case unreadable
}

public extension AntigravityCLI {
    /// The first `agy` whose ACP sign-in keeps an extra account's login in a file when
    /// `AntigravityAccountHome.fileStorageVariables` are set (#265). Older clients may write the
    /// Keychain entry instead, which would silently replace the user's main Antigravity login.
    static let addAccountMinimumVersion = AntigravityVersion(major: 1, minor: 5, patch: 18)

    static func addAccountSupport(versionOutput: String?) -> AntigravityAddAccountSupport {
        guard let versionOutput, let version = AntigravityVersion(versionOutput: versionOutput) else {
            return .unreadable
        }
        return version < addAccountMinimumVersion ? .tooOld : .supported
    }

    /// One `agy --version` through the same runner, environment rules and working folder as a
    /// usage read. `--version` is in the closed command set and starts no sign-in.
    static func readVersionOutput(
        executablePath: String,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) async -> String? {
        var environment = inherited
        for name in AntigravityCLIUsageSource.strippedEnvironment { environment.removeValue(forKey: name) }
        environment["BROWSER"] = AntigravityCLIUsageSource.nonInteractiveBrowser
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = AntigravityCLIUsageSource.disableAutoUpdateValue
        environment["PATH"] = CLIExecutableResolver.resolveLoginPath(
            fallback: "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        )
        let workingDirectory = defaultWorkingDirectory.path
        try? FileManager.default.createDirectory(atPath: workingDirectory, withIntermediateDirectories: true)
        let output = await CLIProcessThread.run { [environment] in
            AntigravityProcessRunner.run(
                .version,
                executable: executablePath,
                interpreter: nil,
                environment: environment,
                workingDirectory: workingDirectory,
                deadline: AntigravityCLIUsageSource.defaultVersionDeadline
            )
        }
        guard let output, output.exitCode == 0, !output.overflowed else { return nil }
        return String(decoding: output.stdout, as: UTF8.self)
    }
}
