import Foundation
import Darwin

/// Reaps a child that outlived a bounded post-SIGKILL wait. A child still in Darwin's exiting
/// state when that wait ends would otherwise never be waited on and stay a zombie for the
/// app's lifetime, so one blocking `waitpid` finishes the job off the caller's path.
enum ChildProcessReaper {
    /// Hand over only a pid this process spawned and has not reaped: the unreaped child still
    /// holds the pid, so it cannot be reused before this wait collects it. A pid reaped
    /// elsewhere returns at once with ECHILD.
    static func reapWhenExited(_ pid: pid_t) {
        guard pid > 0 else { return }
        // Its own thread, as in `CLIProcessThread`: the wait can block for as long as the
        // kernel takes to finish the exit, which must not hold a pooled thread.
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        }
    }
}
