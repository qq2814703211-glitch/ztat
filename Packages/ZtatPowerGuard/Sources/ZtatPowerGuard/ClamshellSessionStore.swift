// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

/// The record grants repair only to a confirmed session. The legacy defaults
/// flag independently records a possible kernel override to clean up.
struct ClamshellSessionStore {
    enum State: Equatable {
        case off
        case preparing(UUID)
        case active(UUID)

        var bytes: Data {
            switch self {
            case .off: Data("off".utf8)
            case .preparing(let session): Data("preparing:\(session.uuidString)".utf8)
            case .active(let session): Data(session.uuidString.utf8)
            }
        }
    }

    let directory: URL
    private var sessionFile: URL { directory.appendingPathComponent("clamshell-session") }
    private var lockFile: URL { directory.appendingPathComponent("clamshell.lock") }

    // Do not wait on authorization just to check a snapshot. Writers must
    // still check at the effect under the lock, not rely on this early read.
    func isCurrent(_ session: UUID) -> Bool {
        let fd = open(lockFile.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }
        return (try? Commit(store: self, fd: fd).activeSession()) == session
    }

    struct Commit {
        fileprivate let store: ClamshellSessionStore
        fileprivate let fd: Int32

        func activeSession() throws -> UUID? {
            guard try lockStat().st_size == 0 else { return nil }
            let data: Data
            do {
                data = try Data(contentsOf: store.sessionFile)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return nil
            }
            return UUID(uuidString: String(decoding: data, as: UTF8.self))
        }

        func prepare(_ session: UUID) throws {
            // Invalidate any previous generation before lifting its fallback
            // revocation. An interrupted preparation cannot grant repair.
            try replace(.preparing(session))
            try setRevoked(false)
        }

        func confirm(_ session: UUID) throws { try replace(.active(session)) }

        func retire() throws {
            do { try replace(.off) }
            catch {
                // An atomically replaced record can fail independently of the
                // already-open lock (e.g. a read-only directory). Persist a
                // deny-only bit on that inode; never recreate or replace it.
                try setRevoked(true)
            }
        }

        fileprivate func lockStat() throws -> stat {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
                throw POSIXError(.EINVAL)
            }
            return info
        }

        private func replace(_ state: State) throws {
            try state.bytes.write(to: store.sessionFile, options: .atomic)
        }

        private func setRevoked(_ revoked: Bool) throws {
            // A zero-length lock is legacy-compatible. A nonempty lock can
            // only disallow repair, never confer it; no parsed payload needed.
            if (try lockStat().st_size != 0) == revoked { return }
            guard ftruncate(fd, revoked ? 1 : 0) == 0, fsync(fd) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func withCommitLock<T>(_ operation: (Commit) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Do not unlink/replace this file: waiters must all lock the same inode.
        let fd = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        let commit = Commit(store: self, fd: fd)
        _ = try commit.lockStat()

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
        return try operation(commit)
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
    case enabled(UUID)
    case superseded
    case failed(String)
    case cleanupRequired(String)

    var confirmed: Bool { legacyResult.success }

    var enabledSession: UUID? {
        if case .enabled(let session) = self { return session }
        return nil
    }

    var requiresCleanup: Bool {
        if case .cleanupRequired = self { return true }
        return false
    }

    var legacyResult: (success: Bool, error: String?) {
        switch self {
        case .confirmed, .enabled: (true, nil)
        case .superseded: (false, "Clamshell session is no longer current")
        case .failed(let message), .cleanupRequired(let message): (false, message)
        }
    }
}
