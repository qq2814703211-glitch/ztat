// SPDX-License-Identifier: GPL-3.0-or-later
// Bounded-concurrency, hard-link-deduplicated, mount-boundary-safe disk walker
// with a stall watchdog so hung FUSE/SMB/Cloud mounts never freeze scans.

import Darwin
import Foundation

public struct DiskWalkMeasurement: Sendable {
    public let bytes: Int64
    public let fileCount: Int
    public let newestModified: Date?
    public let stalled: Bool

    public static let empty = DiskWalkMeasurement(bytes: 0, fileCount: 0, newestModified: nil, stalled: false)
}

public actor SystemDataWalkGate {
    private let maxConcurrent: Int
    private var active: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(maxConcurrent: Int = max(2, ProcessInfo.processInfo.activeProcessorCount)) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    public func acquire() async {
        if active < maxConcurrent {
            active += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

public enum SystemDataDiskWalker {
    public static let sharedGate = SystemDataWalkGate()

    public struct InodeKey: Hashable, Sendable {
        public let device: UInt64
        public let inode: UInt64
    }

    /// Reads boot-volume total, available, and purgeable space.
    public static func volumeOverview(at url: URL = URL(fileURLWithPath: "/")) -> SystemDataVolumeOverview {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else {
            return SystemDataVolumeOverview(totalBytes: 0, availableBytes: 0, importantAvailableBytes: 0)
        }
        let total = Int64(values.volumeTotalCapacity ?? 0)
        let available = Int64(values.volumeAvailableCapacity ?? 0)
        let important = values.volumeAvailableCapacityForImportantUsage ?? available
        return SystemDataVolumeOverview(
            totalBytes: total,
            availableBytes: available,
            importantAvailableBytes: important
        )
    }

    /// Silent Full Disk Access check that never prompts a TCC sheet.
    public static func hasFullDiskAccess() -> Bool {
        let safariDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Safari")
        return (try? FileManager.default.contentsOfDirectory(atPath: safariDir)) != nil
    }

    /// Checks whether `url` resides on the same filesystem volume as `/`.
    public static func isOnBootVolume(_ url: URL) -> Bool {
        guard let rootID = volumeIdentifier(of: URL(fileURLWithPath: "/")),
              let targetID = volumeIdentifier(of: url) else {
            return true
        }
        return rootID.isEqual(targetID)
    }

    public static func volumeIdentifier(of url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    }

    /// Measures allocated disk bytes and newest modification date under `url`.
    /// - Deduplicates hard links (`linkCount > 1`) by `(st_dev, st_ino)` via `lstat`.
    /// - Never follows symlinks and never crosses volume mount boundaries.
    /// - Aborts cleanly if wall-clock exceeds `timeoutSeconds` (returns `stalled: true`).
    public static func measure(
        url: URL,
        timeoutSeconds: TimeInterval = 25,
        skipSubpaths: Set<String> = []
    ) async -> DiskWalkMeasurement {
        guard !Task.isCancelled else { return .empty }
        await sharedGate.acquire()
        if Task.isCancelled {
            await sharedGate.release()
            return .empty
        }
        let worker = Task.detached(priority: .utility) {
            measureSync(url: url, timeoutSeconds: timeoutSeconds, skipSubpaths: skipSubpaths)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        await sharedGate.release()
        return result
    }

    public static func measureSync(
        url: URL,
        timeoutSeconds: TimeInterval = 25,
        skipSubpaths: Set<String> = []
    ) -> DiskWalkMeasurement {
        // ZTAT-PATCH: Walk relative to open descriptors. Descendants can exceed PATH_MAX;
        // never resolve an alias as a scan root or use a child path to open a different tree.
        let root = url.standardizedFileURL
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0 else { return .empty }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeoutSeconds)
        var links = Set<InodeKey>()
        var bytes: Int64 = 0
        var count = 0
        var latest: Date?
        var incomplete = false
        var finished = false

        func add(_ info: stat) {
            let time = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            latest = max(latest ?? time, time)
            guard info.st_mode & S_IFMT == S_IFREG else { return }
            if info.st_nlink > 1 {
                let key = InodeKey(device: UInt64(bitPattern: Int64(info.st_dev)), inode: info.st_ino)
                guard links.insert(key).inserted else { return }
            }
            // One allocated block count per inode, not the logical size of sparse files.
            bytes += max(0, info.st_blocks) * 512
            count += 1
        }

        func descend(_ fd: Int32, parent: String) {
            guard fd >= 0 else { incomplete = true; return }
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == rootInfo.st_dev,
                  let stream = fdopendir(fd) else {
                close(fd)
                incomplete = true
                return
            }
            defer { closedir(stream) }
            while !finished {
                if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline {
                    incomplete = true
                    finished = true
                    return
                }
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno == EINTR { continue }
                    if errno != 0 { incomplete = true }
                    return
                }
                let length = Int(entry.pointee.d_namlen)
                withUnsafePointer(to: &entry.pointee.d_name) { field in
                    field.withMemoryRebound(to: CChar.self, capacity: length + 1) { name in
                        if name[0] == 46 && (length == 1 || (length == 2 && name[1] == 46)) { return }
                        let path = skipSubpaths.isEmpty ? "" : (parent == "/" ? "/" : parent + "/") + String(cString: name)
                        guard !skipSubpaths.contains(path) else { return }
                        var info = stat()
                        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                            if errno != ENOENT { incomplete = true }
                            return
                        }
                        guard info.st_dev == rootInfo.st_dev, info.st_mode & S_IFMT != S_IFLNK else { return }
                        add(info)
                        if info.st_mode & S_IFMT == S_IFDIR {
                            descend(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), parent: path)
                        }
                    }
                }
            }
        }

        switch rootInfo.st_mode & S_IFMT {
        case S_IFDIR: descend(open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), parent: root.path)
        case S_IFREG: add(rootInfo)
        default: return .empty
        }
        if Task.isCancelled { return .empty }
        return DiskWalkMeasurement(bytes: bytes, fileCount: count, newestModified: latest, stalled: incomplete)
    }

    /// Computes `(st_dev, st_ino)` via `lstat(2)` without following symlinks.
    public static func inodeKey(forPath path: String) -> InodeKey? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return InodeKey(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino))
    }

    /// Resolves `realpath(3)` for overlap deduplication.
    public static func canonicalPath(_ url: URL) -> String {
        let p = url.standardizedFileURL.path
        if let resolved = realpath(p, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return p
    }
}
