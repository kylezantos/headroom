import Darwin
import Foundation
import Testing
@testable import HeadroomCore

/// `runLoginShell` against fake shells: the bound must cover reading the output, not only
/// the shell's own run.
struct CLIExecutableResolverLoginShellTests {
    /// A profile's background job inherits stdout and keeps the pipe's write end open after
    /// the shell exits; reading to end-of-file would wait for that job's whole lifetime.
    @Test func aBackgroundJobHoldingStdoutDoesNotHoldTheReadPastTheShellsExit() throws {
        let fixture = try FakeShell { pidFile in
            """
            #!/bin/sh
            sleep 60 &
            echo $! > '\(pidFile)'
            echo '__HEADROOM_EXECUTABLE__'
            echo '/opt/homebrew/bin/claude'
            exit 0
            """
        }
        defer { fixture.cleanUp() }

        let started = Date()
        // Generous bounds: under the parallel suite a finished shell can take seconds to be
        // seen as exited. The old read waited the job's whole 60 seconds.
        let result = CLIExecutableResolver.runLoginShell(command: "ignored", shell: fixture.shell, timeout: 20)
        let elapsed = Date().timeIntervalSince(started)

        #expect(result == .completed("__HEADROOM_EXECUTABLE__\n/opt/homebrew/bin/claude\n"))
        #expect(elapsed < 30)
        #expect(fixture.backgroundJobWasStarted)
    }

    /// More than a pipe buffer of profile output must not block the shell on its write until
    /// the deadline turns a working search into a timeout.
    @Test func outputLargerThanAPipeBufferIsReadWhileTheShellRuns() throws {
        let fixture = try FakeShell { _ in
            """
            #!/bin/sh
            head -c 300000 /dev/zero | tr '\\000' 'x'
            echo
            echo '__HEADROOM_EXECUTABLE__'
            exit 0
            """
        }
        defer { fixture.cleanUp() }

        let result = CLIExecutableResolver.runLoginShell(command: "ignored", shell: fixture.shell, timeout: 20)

        guard case .completed(let output) = result else {
            Issue.record("expected the shell to complete, got \(result)"); return
        }
        #expect(output.utf8.count == 300_000 + 1 + "__HEADROOM_EXECUTABLE__\n".utf8.count)
        #expect(output.hasSuffix("__HEADROOM_EXECUTABLE__\n"))
    }

    @Test func aShellThatNeverExitsStillTimesOut() throws {
        let fixture = try FakeShell { _ in
            """
            #!/bin/sh
            exec sleep 30
            """
        }
        defer { fixture.cleanUp() }

        let started = Date()
        let result = CLIExecutableResolver.runLoginShell(command: "ignored", shell: fixture.shell, timeout: 0.5)

        #expect(result == .timedOut)
        #expect(Date().timeIntervalSince(started) < 15)
    }
}

/// A fake login shell script in its own temporary folder, plus the pid file its background
/// job (if any) writes, so the test can end that job.
private struct FakeShell {
    let directory: URL
    let shell: String
    let pidFile: URL

    init(script: (String) -> String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("headroom-login-shell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        pidFile = directory.appendingPathComponent("background.pid")
        let executable = directory.appendingPathComponent("shell")
        try script(pidFile.path).write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        shell = executable.path
    }

    var backgroundJobWasStarted: Bool { backgroundPid != nil }

    private var backgroundPid: pid_t? {
        (try? String(contentsOf: pidFile, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func cleanUp() {
        if let pid = backgroundPid, pid > 0 { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: directory)
    }
}
