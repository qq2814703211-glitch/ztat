// SPDX-License-Identifier: GPL-3.0-or-later
// ZTAT-PATCH: Own each Vitals subprocess, its stdout and its reap in one lifecycle.

import Darwin
import Foundation

/// Synchronous on the existing Vitals sampling/inspection queue. No extra GCD
/// worker reads the pipe or waits on Foundation's Process termination machinery.
internal enum VitalsCommandProcess {
    static func stdout(_ path: String, arguments: [String], timeout: TimeInterval) -> String? {
        var descriptors = [Int32](repeating: -1, count: 2)
        guard pipe(&descriptors) == 0 else { return nil }
        let readEnd = descriptors[0]
        let writeEnd = descriptors[1]
        defer { close(readEnd) }

        let pid: pid_t? = {
            // The parent's write end must be gone before waiting for EOF.
            defer { close(writeEnd) }
            guard fcntl(readEnd, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(writeEnd, F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(readEnd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
            return spawn(path, arguments: arguments, writeEnd: writeEnd)
        }()
        guard let pid else { return nil }

        var child = Child(pid: pid, readEnd: readEnd)
        if child.collect(until: .now + .seconds(timeout), keepsOutput: true) {
            _ = reap(pid)
            // Preserve the existing stdout contract, even for a nonzero exit.
            return String(data: child.output, encoding: .utf8)
        }
        child.terminateAndReap()
        return nil
    }

    private struct Child {
        let pid: pid_t
        let readEnd: Int32
        private(set) var output = Data()
        private var buffer = [UInt8](repeating: 0, count: 32 * 1024)
        private var sawEOF = false
        private var exited = false
        private var ownsChild = true

        init(pid: pid_t, readEnd: Int32) {
            self.pid = pid
            self.readEnd = readEnd
        }

        mutating func collect(until deadline: ContinuousClock.Instant, keepsOutput: Bool) -> Bool {
            while ContinuousClock.now < deadline {
                observeExit()
                guard ownsChild else { return false }
                if exited && sawEOF { return true }
                if !sawEOF {
                    let count = buffer.withUnsafeMutableBytes { read(readEnd, $0.baseAddress, $0.count) }
                    if count > 0 {
                        if keepsOutput { output.append(contentsOf: buffer.prefix(count)) }
                        continue // check the deadline even while a writer is continuously ready
                    }
                    if count == 0 {
                        sawEOF = true
                        continue
                    }
                    if errno == EINTR { continue }
                    guard errno == EAGAIN || errno == EWOULDBLOCK else { return false }
                }
                guard waitForRead(sawEOF ? -1 : readEnd, until: deadline) else { return false }
            }
            return false
        }

        mutating func terminateAndReap() {
            observeExit()
            guard ownsChild else { return }
            _ = kill(-pid, SIGTERM)
            _ = collect(until: .now + .milliseconds(500), keepsOutput: false)
            guard ownsChild else { return }
            // The leader may already have exited while descendants still own
            // stdout. Its unreaped PID reserves the PGID through both signals.
            _ = kill(-pid, SIGKILL)

            let deadline = ContinuousClock.now + .milliseconds(500)
            repeat {
                observeExit()
                guard ownsChild else { return }
                if exited, reap(pid) { return }
            } while waitForRead(-1, until: deadline)

            // SIGKILL can be delayed by the kernel. Hand off only reaping, not
            // a pipe or a parked thread, so the caller still has a deadline.
            reapOnExit(pid)
        }

        private mutating func observeExit() {
            guard !exited, ownsChild else { return }
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == -1 {
                if errno == EINTR { continue }
                // Do not signal a PID/PGID we can no longer establish ownership of.
                ownsChild = false
                return
            }
            exited = info.si_pid == pid
        }
    }

    /// Check process exit at most one short slice later, even when stdout was
    /// closed early or a descendant is keeping the pipe open without writing.
    private static func waitForRead(_ fd: Int32, until deadline: ContinuousClock.Instant) -> Bool {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { return false }
        let slice = min(remaining, .milliseconds(20)).components
        let milliseconds = Int32((slice.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&descriptor, 1, milliseconds) >= 0 || errno == EINTR
    }

    private static func reap(_ pid: pid_t) -> Bool {
        while true {
            let result = waitpid(pid, nil, WNOHANG)
            if result == pid { return true }
            if result == 0 { return false }
            if errno != EINTR { return true } // no longer waitable by this process
        }
    }

    private static let reaper = DispatchQueue(label: "dev.ztat.vitals.command-reaper", qos: .utility)

    private static func reapOnExit(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: reaper)
        let reapIfReady: @Sendable () -> Void = {
            guard !source.isCancelled, reap(pid) else { return }
            source.cancel()
        }
        source.setEventHandler(handler: reapIfReady)
        source.resume()
        // Also cover an exit between the last synchronous check and registration.
        reaper.async(execute: reapIfReady)
    }

    private static func spawn(_ path: String, arguments: [String], writeEnd: Int32) -> pid_t? {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        // Start a new session atomically: the child is its own group leader
        // and our timeout signals cannot reach the app or another command.
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                        | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)) == 0,
              posix_spawnattr_setsigmask(&attributes, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0 else { return nil }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        let outputAction = writeEnd == STDOUT_FILENO
            ? posix_spawn_file_actions_addinherit_np(&actions, writeEnd)
            : posix_spawn_file_actions_adddup2(&actions, writeEnd, STDOUT_FILENO)
        guard outputAction == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }

        let strings = ([path] + arguments).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard strings.allSatisfy({ $0 != nil }) else { return nil }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, &attributes, strings + [nil], environ) == 0 else { return nil }
        return pid
    }
}
