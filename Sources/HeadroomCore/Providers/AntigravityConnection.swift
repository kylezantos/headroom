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
    static let installationURL = URL(string: "https://antigravity.google/")!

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
          echo "The Antigravity CLI moved or is no longer executable. Reopen Headroom and try again."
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
