import Foundation
import Testing
@testable import HeadroomCore

/// E2 (copy audit 08): every provider's sign-in script says the CLI "moved or can’t be
/// opened", never the file-permission term "no longer executable". Only the printed line
/// changed; the `-x` check and its exit status stay as they were.
struct SetupScriptMovedLineTests {
    private static let path = "/opt/homebrew/bin/tool"

    private static let scripts: [(name: String, script: String)] = [
        ("codex", CodexCLI.loginScript(executablePath: path)),
        ("grok", GrokCLI.loginScript(executablePath: path)),
        ("cursor", CursorCLI.loginScript(executablePath: path)),
        ("cursor trust", CursorCLI.workspaceTrustScript(executablePath: path, workspaceDirectory: "/tmp/work")),
        ("opencode", OpenCodeCLI.loginScript(executablePath: path, home: .builtIn)),
        ("antigravity", AntigravityCLI.loginScript(executablePath: path)),
        ("copilot", CopilotCLI.loginScript(executablePath: path)),
    ]

    @Test func everyScriptSaysMovedOrCantBeOpened() {
        for (name, script) in Self.scripts {
            #expect(!script.contains("no longer executable"), "\(name)")
            #expect(script.contains(" moved or can’t be opened. Reopen Headroom and try again.\""), "\(name)")
            #expect(script.contains("if [[ ! -x '\(Self.path)' ]]; then"), "\(name)")
            #expect(script.contains("exit 127"), "\(name)")
        }
    }
}
