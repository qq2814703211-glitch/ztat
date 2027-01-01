// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation
import Testing
@testable import ZtatPowerGuard

private final class ClamshellCommitRig: @unchecked Sendable {
    let directory: URL
    private let suite = "ClamshellCommitTests.\(UUID())"
    private let lock = NSLock()
    private var root: Bool? = false
    private var effects: [Bool] = []
    private var failRecordAfterOn = false
    private var denyOff = false

    init() throws {
        // Foundation's temporaryDirectory can ignore TMPDIR on macOS.
        let temp = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory(), isDirectory: true)
        directory = temp.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    var owned: Bool {
        let reader = defaults
        _ = reader.synchronize()
        return reader.bool(forKey: PowerGuardDefaultsKey.sleepDisabledOwned)
    }
    var observed: Bool? { lock.withLock { root } }
    var writes: [Bool] { lock.withLock { effects } }

    func engine() -> ClamshellSudoEngine {
        ClamshellSudoEngine(sessionStore: { ClamshellSessionStore(directory: self.directory) },
                           clamshellDefaults: { self.defaults }, readClamshell: { self.observed },
                           runClamshell: { enabled, _ in
            self.lock.withLock {
                if !enabled && self.denyOff { return (1, "test authorization denied") }
                self.effects.append(enabled)
                self.root = enabled
                if enabled && self.failRecordAfterOn {
                    self.failRecordAfterOn = false
                    precondition(chmod(self.directory.path, 0o500) == 0)
                }
                return (0, "")
            }
        })
    }

    func silentlyLoseKernelProtection() { lock.withLock { root = false } }
    func denyRecordReplacementAfterNextOn(denyRollback: Bool = false) {
        lock.withLock {
            failRecordAfterOn = true
            denyOff = denyRollback
        }
    }
    func rejectPowerOff() { lock.withLock { denyOff = true } }
    func allowPowerOff() { lock.withLock { denyOff = false } }
    func cleanup() {
        _ = chmod(directory.path, 0o700)
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }
}

@Suite("PowerGuard shared sleep commit")
struct ClamshellCommitTests {
    @Test func repeatedEnableKeepsTheConfirmedSessionUntilExplicitOff() async throws {
        let rig = try ClamshellCommitRig()
        defer { rig.cleanup() }
        let app = rig.engine()
        let cli = rig.engine()
        let original = UUID()
        #expect((await app.setSleepDisabled(.enable(original), allowInteractivePrompt: true)).legacyResult.success)
        #expect(cli.setSleepDisabledSync(true).success)
        #expect(app.isClamshellSessionCurrent(original))
        rig.silentlyLoseKernelProtection()
        #expect((await app.setSleepDisabled(.repair(original), allowInteractivePrompt: false)).legacyResult.success)
        #expect(rig.observed == true)
        #expect(cli.setSleepDisabledSync(false).success)
        #expect(cli.setSleepDisabledSync(true).success)
        #expect(!app.isClamshellSessionCurrent(original))
        #expect(await app.setSleepDisabled(.repair(original), allowInteractivePrompt: false) == .superseded)
        #expect(rig.observed == true)
        #expect(rig.owned)
    }

    @Test(.enabled(if: geteuid() != 0, "Directory permissions must apply to the fixture"))
    func offRetiresRepairWhenTheRecordCannotBeReplaced() async throws {
        let rig = try ClamshellCommitRig()
        defer { rig.cleanup() }
        let app = rig.engine()
        let cli = rig.engine()
        let session = UUID()
        #expect((await app.setSleepDisabled(.enable(session), allowInteractivePrompt: true)).legacyResult.success)
        try #require(chmod(rig.directory.path, 0o500) == 0)
        #expect(cli.setSleepDisabledSync(false).success)
        #expect(await app.setSleepDisabled(.repair(session), allowInteractivePrompt: false) == .superseded)
        #expect(rig.observed == false)
        #expect(!rig.owned)
        #expect(rig.writes == [true, false])
    }

    @Test(.enabled(if: geteuid() != 0, "Directory permissions must apply to the fixture"))
    func deniedOffStillRevokesRepairAndRetryStartsANewSession() async throws {
        let rig = try ClamshellCommitRig()
        defer { rig.cleanup() }
        let app = rig.engine()
        let cli = rig.engine()
        let retired = UUID()
        try #require((await app.setSleepDisabled(.enable(retired), allowInteractivePrompt: true)).legacyResult.success)
        try #require(chmod(rig.directory.appendingPathComponent("clamshell-session").path, 0o400) == 0)
        try #require(chmod(rig.directory.path, 0o500) == 0)
        rig.rejectPowerOff()
        let failedStop = cli.setSleepDisabledSync(false)
        #expect(!failedStop.success)
        #expect(failedStop.error?.contains("SleepDisabled=ON") == true)
        #expect(!app.isClamshellSessionCurrent(retired))
        #expect(rig.observed == true)
        #expect(rig.owned)
        rig.silentlyLoseKernelProtection()
        #expect(await app.setSleepDisabled(.repair(retired), allowInteractivePrompt: false) == .superseded)
        #expect(rig.observed == false)
        #expect(rig.writes == [true])

        rig.allowPowerOff()
        #expect(cli.setSleepDisabledSync(false).success)
        #expect(!rig.owned)
        try #require(chmod(rig.directory.path, 0o700) == 0)
        let next = UUID()
        #expect((await app.setSleepDisabled(.enable(next), allowInteractivePrompt: true)).legacyResult.success)
        #expect(app.isClamshellSessionCurrent(next))
        #expect(await app.setSleepDisabled(.repair(retired), allowInteractivePrompt: false) == .superseded)
        #expect(rig.observed == true)
        #expect(rig.owned)
        #expect(rig.writes == [true, false, true])
    }

    @Test(.enabled(if: geteuid() != 0, "Directory permissions must apply to the fixture"))
    func newEnableWithUnwritableRecordDoesNotReachTheKernel() throws {
        let rig = try ClamshellCommitRig()
        defer { rig.cleanup() }
        let cli = rig.engine()
        try #require(cli.setSleepDisabledSync(false).success) // Create the lock before denying replacement.
        try #require(chmod(rig.directory.path, 0o500) == 0)
        let result = cli.setSleepDisabledSync(true)
        #expect(!result.success)
        #expect(rig.observed == false)
        #expect(!rig.owned)
        #expect(rig.writes == [false])
        try #require(chmod(rig.directory.path, 0o700) == 0)
        #expect(cli.setSleepDisabledSync(true).success)
        #expect(rig.observed == true)
        #expect(rig.owned)
    }

    @Test(.enabled(if: geteuid() != 0, "Directory permissions must apply to the fixture"))
    func enableThatCannotConfirmItsSessionRollsBackBeforeReturningFailure() throws {
        let rig = try ClamshellCommitRig()
        defer { rig.cleanup() }
        let cli = rig.engine()
        rig.denyRecordReplacementAfterNextOn()
        let result = cli.setSleepDisabledSync(true)
        #expect(!result.success)
        #expect(result.error?.contains("SleepDisabled=OFF") == true)
        #expect(rig.observed == false)
        #expect(!rig.owned)
        #expect(rig.writes == [true, false])
    }

    @Test(.enabled(if: geteuid() != 0, "Directory permissions must apply to the fixture"))
    func failedCompensationReportsObservedOnAndKeepsCleanupForRetry() throws {
        let rig = try ClamshellCommitRig()
        defer { rig.cleanup() }
        let cli = rig.engine()
        rig.denyRecordReplacementAfterNextOn(denyRollback: true)
        let result = cli.setSleepDisabledSync(true)
        #expect(!result.success)
        #expect(result.error?.contains("SleepDisabled=ON") == true)
        #expect(result.error?.contains("test authorization denied") == true)
        #expect(rig.observed == true)
        #expect(rig.owned)
        rig.allowPowerOff()
        #expect(cli.setSleepDisabledSync(false).success)
        #expect(rig.observed == false)
        #expect(!rig.owned)
    }
}
