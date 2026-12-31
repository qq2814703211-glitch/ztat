// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import Testing
@testable import ZtatStatsHost

@Suite("Vitals command lifecycle", .serialized)
struct VitalsCommandLifecycleTests {
    @Test("An exited command cannot leave its inherited stdout and descendant alive past the deadline")
    func descendantHoldingOutput() throws {
        let fixture = try CommandFixture()
        defer { fixture.remove() }
        let started = ContinuousClock.now
        let result = fixture.run("""
            /bin/sleep 5 &
            printf '%s %s\\n' "$$" "$!" > "$1"
            exit 0
            """, timeout: 0.4)
        let elapsed = started.duration(to: .now)
        let pids = try fixture.pids(expectedCount: 2)
        #expect(result == nil)
        #expect(elapsed < .seconds(2))
        #expect(waitForDisappearance(pids), "Command or inherited writer still exists: \(pids)")
    }

    @Test("A command that closes stdout but ignores TERM is still forced to exit and reaped")
    func ignoresTerminateAfterClosingOutput() throws {
        let fixture = try CommandFixture()
        defer { fixture.remove() }
        let started = ContinuousClock.now
        let result = fixture.run("""
            trap '' TERM
            printf '%s\\n' "$$" > "$1"
            exec /bin/sleep 5 >&-
            """, timeout: 0.4)
        #expect(result == nil)
        #expect(started.duration(to: .now) < .seconds(2))
        let pids = try fixture.pids(expectedCount: 1)
        #expect(waitForDisappearance(pids), "Timed-out child still exists: \(pids)")
    }

    @Test("A command that handles TERM gets the chance to exit; late stdout is not returned")
    func cooperativeTimeout() throws {
        let fixture = try CommandFixture()
        defer { fixture.remove() }
        let result = fixture.run("""
            trap 'printf terminated > "$1.term"; exit 0' TERM
            printf '%s\\n' "$$" > "$1"
            printf 'prefix\\n'
            while :; do /bin/sleep 0.05; done
            """, timeout: 0.4)
        #expect(result == nil)
        let pids = try fixture.pids(expectedCount: 1)
        #expect(fixture.didHandleTerminate)
        #expect(waitForDisappearance(pids))
    }

    @Test("Repeated overlapping timeouts do not leave live children or block the next real command")
    func repeatedTimeouts() throws {
        let fixture = try CommandFixture()
        defer { fixture.remove() }
        let outcomes = CommandOutcomes()
        DispatchQueue.concurrentPerform(iterations: 4) { index in
            let file = "\(fixture.processFileName).\(index)"
            let value = VitalsAuxiliaryScanner.runCommand("/bin/sh", args: ["-c", """
                trap '' TERM
                /bin/sleep 5 &
                printf '%s %s\\n' "$$" "$!" > "$1"
                wait
                """, "vitals-fixture", file], timeoutSeconds: 0.4)
            outcomes.record(value)
        }
        let pids = try (0..<4).flatMap { try fixture.pids(expectedCount: 2, suffix: ".\($0)") }
        #expect(outcomes.timeouts == 4)
        #expect(waitForDisappearance(pids), "Residual children after four timeouts: \(pids)")
        #expect(VitalsAuxiliaryScanner.runCommand("/bin/ps", args: ["-p", "\(getpid())", "-o", "pid="], timeoutSeconds: 2)?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpid())")
    }

    @Test("Large stdout is drained in full; stderr and a nonzero status do not change the stdout projection")
    func fullOutput() {
        let output = VitalsAuxiliaryScanner.runCommand("/bin/sh", args: ["-c", """
            /usr/bin/awk 'BEGIN { for (i=0; i<10000; ++i) print "0123456789abcdef" }'
            printf 'diagnostic only\\n' >&2
            printf 'tail\\n'
            exit 7
            """], timeoutSeconds: 2)
        let expected = String(repeating: "0123456789abcdef\n", count: 10000) + "tail\n"
        #expect(output?.utf8.count == expected.utf8.count)
        #expect(matches(output, expected))
    }

    @Test("Missing commands, invalid UTF-8 and successful empty stdout stay distinct")
    func outputContract() {
        #expect(VitalsAuxiliaryScanner.runCommand("/dev/null/no-command", args: [], timeoutSeconds: 1) == nil)
        #expect(VitalsAuxiliaryScanner.runCommand("/bin/sh", args: ["-c", "printf '\\377'"], timeoutSeconds: 1) == nil)
        #expect(VitalsAuxiliaryScanner.runCommand("/usr/bin/true", args: [], timeoutSeconds: 1) == "")
    }

    @Test("The real lsof scanner reports an isolated loopback listener through the normal port projection")
    func listeningPortProjection() throws {
        let listener = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) }
        }
        try #require(bindResult == 0 && listen(listener, 1) == 0)
        let nameResult = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        try #require(nameResult == 0)
        let port = UInt16(bigEndian: address.sin_port)
        let row = try #require(VitalsProcessEngine.scanListeningPorts().first { $0.pid == getpid() && $0.port == port })
        #expect(row.address == "127.0.0.1")
        #expect(!row.isNetworkExposed)
    }

    private func matches(_ output: String?, _ expected: String) -> Bool {
        output == expected
    }
}

private struct CommandFixture {
    private let directory: URL
    private var pidFile: URL { directory.appendingPathComponent("pids") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func run(_ script: String, timeout: TimeInterval) -> String? {
        VitalsAuxiliaryScanner.runCommand("/bin/sh", args: ["-c", script, "vitals-fixture", pidFile.path], timeoutSeconds: timeout)
    }

    var processFileName: String { pidFile.path }
    var didHandleTerminate: Bool { FileManager.default.fileExists(atPath: "\(pidFile.path).term") }

    func pids(expectedCount: Int, suffix: String = "") throws -> [pid_t] {
        let text = try String(contentsOfFile: pidFile.path + suffix, encoding: .utf8)
        let pids = text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
        try #require(pids.count == expectedCount)
        try #require(pids.allSatisfy { $0 > 1 })
        return pids
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private final class CommandOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var timeouts: Int { lock.withLock { count } }

    func record(_ value: String?) {
        if value == nil { lock.withLock { count += 1 } }
    }
}

private func waitForDisappearance(_ pids: [pid_t]) -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(700)
    repeat {
        if pids.allSatisfy({ kill($0, 0) == -1 && errno == ESRCH }) { return true }
        Thread.sleep(forTimeInterval: 0.01)
    } while ContinuousClock.now < deadline
    return false
}
