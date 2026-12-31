// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import Testing
@testable import ZtatCleaner

@Suite("System Data changes")
struct SystemDataSyncTests {
    @Test func excludesSymlinkRootsAndCountsOnlyOneLink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("source")
        let alias = root.appendingPathComponent("alias")
        let hidden = root.appendingPathComponent("skipped")
        try Data(repeating: 5, count: 16384).write(to: original)
        try fm.linkItem(at: original, to: root.appendingPathComponent("second"))
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try fm.createDirectory(at: hidden, withIntermediateDirectories: false)
        try Data([1]).write(to: hidden.appendingPathComponent("untouched"))
        let result = SystemDataDiskWalker.measureSync(url: root, skipSubpaths: [hidden.path])
        #expect(result.fileCount == 1)
        #expect(!result.stalled)
        #expect(result.bytes == SystemDataDiskWalker.measureSync(url: original).bytes)
        #expect(SystemDataDiskWalker.measureSync(url: alias).fileCount == 0)
        #expect(SystemDataDiskWalker.measureSync(url: root).fileCount == 2)
        #expect(SystemDataDiskWalker.measureSync(url: root, timeoutSeconds: 0).stalled)
    }

    @Test func nestedDirectoriesBeyondPathMax() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var directories = [open(root.path, O_RDONLY | O_DIRECTORY)]
        let name = String(repeating: "z", count: 200)
        defer {
            for fd in directories.reversed() {
                _ = unlinkat(fd, "leaf", 0)
                _ = unlinkat(fd, name, AT_REMOVEDIR)
                close(fd)
            }
        }
        for _ in 0..<6 {
            let parent = try #require(directories.last)
            try #require(mkdirat(parent, name, 0o700) == 0)
            let child = openat(parent, name, O_RDONLY | O_DIRECTORY)
            try #require(child >= 0)
            directories.append(child)
        }
        let last = try #require(directories.last)
        let file = openat(last, "leaf", O_CREAT | O_WRONLY, 0o600)
        try #require(file >= 0)
        close(file)
        #expect(SystemDataDiskWalker.measureSync(url: root).fileCount == 1)
    }

    @Test func reviewOfflineContentAndKeepDockerScope() {
        #expect(SystemDataProbes.cacheSafety("com.spotify.client") == .review)
        #expect(SystemDataProbes.cacheSafety("Mail Downloads") == .review)
        #expect(SystemDataProbes.cacheSafety("JetBrains") == .review)
        #expect(SystemDataProbes.cacheSafety("example") == .safe)
        let action = SystemDataAction.dockerPrune(binary: "docker", endpoint: "unix:///example.sock", engine: "measured", resource: "image")
        #expect(action.previewCommand.contains("--host unix:///example.sock"))
    }
}
