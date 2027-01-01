// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

/// The file authorizes repair for exactly one confirmed enable. The legacy
/// defaults flag is separate: it records a possible override to clean up.
struct ClamshellSessionStore {
    let directory: URL
    private var sessionFile: URL { directory.appendingPathComponent("clamshell-session") }

    // An atomic replacement lets the watcher check a snapshot without taking the
    // write lock (which may be held by another process awaiting authorization).
    func isCurrent(_ session: UUID) -> Bool {
        (try? Data(contentsOf: sessionFile)) == Data(session.uuidString.utf8)
    }

    // Only called while holding the commit lock. Absence/corruption grants no repair.
    func record(_ session: UUID?) throws {
        try Data((session?.uuidString ?? "off").utf8).write(to: sessionFile, options: .atomic)
    }

    func withCommitLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Do not unlink/replace this file: waiters must all lock the same inode.
        let path = directory.appendingPathComponent("clamshell.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            throw POSIXError(.EINVAL)
        }

        // An interactive auth prompt in another process must not block quit forever.
        let deadline = ContinuousClock.now + .seconds(8)
        while flock(fd, LOCK_EX | LOCK_NB) == -1 {
            let error = errno
            guard error == EWOULDBLOCK || error == EINTR else {
                throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
            }
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            if error == EWOULDBLOCK { Thread.sleep(forTimeInterval: 0.025) }
        }
        return try operation()
    }
}

enum ClamshellChange: Equatable, Sendable {
    case enable(UUID)
    case repair(UUID)
    case disable

    var enabled: Bool { self != .disable }
    var session: UUID? {
        switch self {
        case .enable(let session), .repair(let session): session
        case .disable: nil
        }
    }
}

enum ClamshellChangeResult: Equatable, Sendable {
    case confirmed
    case superseded
    case failed(String)

    var legacyResult: (success: Bool, error: String?) {
        switch self {
        case .confirmed: (true, nil)
        case .superseded: (false, "Clamshell session is no longer current")
        case .failed(let message): (false, message)
        }
    }
}
