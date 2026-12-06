import Darwin
import Foundation
import Testing
@testable import HeadroomCore

struct ChildProcessReaperTests {
    @Test func aChildHandedOverIsReapedOnceItExits() async throws {
        let pid = try spawnChild("sleep 0.2")

        ChildProcessReaper.reapWhenExited(pid)

        #expect(await isReaped(pid))
    }

    @Test func aPidAlreadyReapedReturnsWithoutBlocking() throws {
        let pid = try spawnChild("exit 0")
        var status: Int32 = 0
        #expect(waitpid(pid, &status, 0) == pid)

        ChildProcessReaper.reapWhenExited(pid)
        ChildProcessReaper.reapWhenExited(0)
    }

    /// A leader that exits on SIGTERM is reaped inside `terminate()`, so it is gone the moment
    /// `terminate()` returns rather than whenever a background wait gets to it.
    @Test func terminateStillReapsALeaderThatExitsOnTermBeforeReturning() throws {
        let process = try #require(StdioChildProcess.spawn(
            path: "/bin/sh",
            arguments: ["sh", "-c", "echo $$; exec sleep 30"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: NSTemporaryDirectory()
        ))
        var output = Data()
        let deadline = Date().addingTimeInterval(3)
        while !output.contains(UInt8(ascii: "\n")), Date() < deadline {
            guard process.readOutput(into: &output, deadline: deadline) else { break }
        }
        let leader = try #require(pid_t(String(decoding: output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))

        process.terminate()

        #expect(isReapedNow(leader))
    }

    private func spawnChild(_ script: String) throws -> pid_t {
        let arguments = ["sh", "-c", script].map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        var pid: pid_t = 0
        try #require(posix_spawn(&pid, "/bin/sh", nil, nil, arguments, nil) == 0)
        return pid
    }

    /// Asks with `WNOWAIT`, which never reaps, so only the reaper can make this true.
    private func isReapedNow(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1 && errno == ECHILD
    }

    private func isReaped(_ pid: pid_t) async -> Bool {
        for _ in 0..<250 {
            if isReapedNow(pid) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
