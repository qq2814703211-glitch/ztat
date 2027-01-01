// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
import ZtatCore
@testable import ZtatPowerGuard

@MainActor
private final class ClamshellRig {
    struct Write: Equatable {
        var enabled: Bool
        var allowPrompt: Bool
    }

    private let suite = "PowerGuardClamshellTests.\(UUID())"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    let display = PowerGuardTestDisplay()
    var observed = PowerGuardTelemetry()
    var writes: [Write] = []
    var holdNextEnable = false
    var pendingEnable: CheckedContinuation<Void, Never>?
    var committedSession: UUID?
    var ownsSleepDisable = false {
        didSet { if !ownsSleepDisable { committedSession = nil } }
    }
    var rejectEnable = false
    var rejectClear = false
    var kernelUnknownAfterEnable = false
    var quitClears = 0
    var enforcedSleeps = 0
    var activeAssertions = Set<UInt32>()
    var rootReads = 0
    var fullReads = 0
    var watchStarts = 0
    var watchEnds = 0

    lazy var coordinator: PowerGuardCoordinator = {
        var system = PowerGuardSystem(display: display, snapshot: { [unowned self] _ in
            fullReads += 1
            return observed
        }, isSessionLocked: { false })
        system.readClamshellState = { [unowned self] in
            rootReads += 1
            return (observed.observedLidClosed, observed.observedSleepDisabled)
        }
        system.beginClamshellWatchActivity = { [unowned self] in
            watchStarts += 1
            return { [unowned self] in watchEnds += 1 }
        }
        system.createIdleAssertion = { [unowned self] display in
            let id: UInt32 = display ? 2 : 1
            activeAssertions.insert(id)
            return id
        }
        system.releaseIdleAssertion = { [unowned self] id in _ = activeAssertions.remove(id) }
        system.ownsSleepDisable = { [unowned self] in ownsSleepDisable }
        system.isClamshellSessionCurrent = { [unowned self] in committedSession == $0 }
        system.writeSleepDisabled = { @MainActor [unowned self] change, allowPrompt in
            let enabled = change.enabled
            if enabled && holdNextEnable {
                holdNextEnable = false
                await withCheckedContinuation { pendingEnable = $0 }
            }
            if case .repair(let session) = change, committedSession != session { return .superseded }
            writes.append(Write(enabled: enabled, allowPrompt: allowPrompt))
            if enabled && rejectEnable { return .failed("authorization denied") }
            if !enabled && rejectClear { return .failed("authorization denied") }
            ownsSleepDisable = enabled
            committedSession = change.session
            if enabled && kernelUnknownAfterEnable {
                observed.observedSleepDisabled = nil
            } else {
                observed.sleepDisabledKernel = enabled
            }
            if case .enable(let id) = change { return .enabled(id) }
            return .confirmed
        }
        system.stopClamshellWrites = { [unowned self] restore in
            if restore {
                quitClears += 1
                ownsSleepDisable = false
                observed.sleepDisabledKernel = false
            }
            return (true, nil)
        }
        system.enforceLidSleepIfClosed = { [unowned self] in enforcedSleeps += 1 }
        return PowerGuardCoordinator(system: system, defaults: defaults)
    }()

    func cleanup() {
        finishPendingEnable()
        coordinator.stopForTermination()
        defaults.removePersistentDomain(forName: suite)
    }

    func finishPendingEnable() {
        pendingEnable?.resume()
        pendingEnable = nil
    }

    func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    func setLid(closed: Bool, onAC: Bool, displayAsleep: Bool? = nil) {
        observed.lidClosed = closed
        observed.displayAsleep = displayAsleep ?? closed
        observed.isOnACPower = onAC
        observed.batteryPercentage = 80
        coordinator.handleHardwareEvent()
    }
}

@Suite("PowerGuard clamshell session")
struct PowerGuardClamshellTests {
    @Test @MainActor
    func remoteReadyRepairsLossAcrossTwoCloseAndPowerCycles() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.enableRemoteReadyMode(duration: .oneHour)
        try #require(await rig.waitUntil { !coordinator.isBusy })
        try #require(coordinator.currentSnapshot.isClamshellLocked)
        let originalDeadline = coordinator.expirationDate
        rig.setLid(closed: true, onAC: true)
        #expect(rig.writes.count == 1, "A still effective clamshell lock does not require another write")
        rig.setLid(closed: false, onAC: true)

        rig.observed.sleepDisabledKernel = false
        rig.setLid(closed: true, onAC: false)
        #expect(!coordinator.currentSnapshot.isClamshellLocked, "Idle assertions are not proof of lid protection")
        #expect(coordinator.currentSnapshot.isIdleKeepAwakeActive)
        try #require(await rig.waitUntil { coordinator.currentSnapshot.isClamshellLocked })
        #expect(!coordinator.currentSnapshot.isOnACPower)
        #expect(coordinator.expirationDate == originalDeadline)
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true), .init(enabled: true, allowPrompt: false)])

        rig.setLid(closed: false, onAC: false)
        rig.observed.sleepDisabledKernel = false
        rig.setLid(closed: true, onAC: true)
        try #require(await rig.waitUntil { coordinator.currentSnapshot.isClamshellLocked })
        #expect(coordinator.currentSnapshot.isOnACPower)
        #expect(rig.writes.count == 3)
        #expect(rig.writes.last == .init(enabled: true, allowPrompt: false))
        #expect(rig.display.userActivityCount == 0)
    }

    @Test @MainActor
    func silentLossWellAfterClosedLidPowerSwitchRecoversBeforeReopening() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.observed.sleepDisabledKernel = false
        // Match the physical failure: clamshell-only, healthy battery, display not reported asleep.
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        rig.setLid(closed: true, onAC: true, displayAsleep: false)
        rig.setLid(closed: true, onAC: false, displayAsleep: false)
        try await Task.sleep(for: .seconds(22))
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true)])
        #expect(!coordinator.currentSnapshot.isIdleKeepAwakeActive)

        // The kernel changes without any lid, power-source, display or workspace callback.
        rig.observed.sleepDisabledKernel = false
        let injectedAt = ContinuousClock.now
        let recoveredWhileClosed = await rig.waitUntil(timeout: .seconds(5)) {
            rig.observed.observedSleepDisabled == true && !coordinator.isBusy
        }
        print("Delayed OFF replay: recoveredWhileClosed=\(recoveredWhileClosed) "
              + "writesBeforeReopen=\(rig.writes.count) elapsed=\(injectedAt.duration(to: .now))")
        #expect(recoveredWhileClosed, "Clamshell protection must be restored without waiting for another lid event")
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true), .init(enabled: true, allowPrompt: false)])
        #expect(coordinator.currentSnapshot.isLidClosed)
        #expect(!coordinator.currentSnapshot.isDisplayAsleep)
        #expect(coordinator.currentSnapshot.clamshellProtection == .protected)
        #expect(rig.activeAssertions.isEmpty)
        #expect(rig.display.blackoutRestores == 0)
        #expect(rig.display.userActivityCount == 0)

        rig.setLid(closed: false, onAC: false)
        #expect(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        #expect(rig.writes.count == 2, "Opening the lid is a positive control, not the point at which protection should recover")
        #expect(rig.display.blackoutRestores == 1)
    }

    @Test @MainActor
    func silentLossAfterReopeningAndReturningToACRecoversWithoutPanel() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.setLid(closed: false, onAC: true)
        rig.observed.sleepDisabledKernel = false
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        rig.setLid(closed: true, onAC: true, displayAsleep: false)
        rig.setLid(closed: true, onAC: false, displayAsleep: false)
        rig.setLid(closed: false, onAC: false)
        rig.setLid(closed: false, onAC: true)
        let returnedToAC = ContinuousClock.now
        let fullReadsAtReconnect = rig.fullReads

        // Run 1445: both probes first saw OFF more than 63 seconds after return to AC.
        // The panel is never opened; after the last edge the only input is a quiet root-domain change.
        try await Task.sleep(for: .seconds(64))
        #expect(rig.fullReads == fullReadsAtReconnect + 2, "The quiet window only takes the two existing full edge snapshots")
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true)])
        try #require(coordinator.currentSnapshot.clamshellProtection == .protected)
        let session = try #require(rig.committedSession)
        try #require(rig.ownsSleepDisable)
        let rootReadsBeforeLoss = rig.rootReads
        rig.observed.sleepDisabledKernel = false
        let lostAt = ContinuousClock.now
        let recoveredWithoutInput = await rig.waitUntil(timeout: .seconds(5)) {
            rig.observed.observedSleepDisabled == true && !coordinator.isBusy
        }
        print("Open AC quiet replay: dropAfterAC=\(returnedToAC.duration(to: lostAt)) "
              + "recoveredWithoutInput=\(recoveredWithoutInput) elapsed=\(lostAt.duration(to: .now)) "
              + "rootReadsAfterLoss=\(rig.rootReads - rootReadsBeforeLoss) writes=\(rig.writes.count)")
        #expect(recoveredWithoutInput, "An active session must recover without a panel refresh or another hardware event")
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true), .init(enabled: true, allowPrompt: false)])
        #expect(!coordinator.currentSnapshot.isLidClosed && coordinator.currentSnapshot.isOnACPower)
        #expect(rig.committedSession == session && rig.ownsSleepDisable)
        #expect(rig.activeAssertions.isEmpty)
        #expect(rig.display.userActivityCount == 0)

        // Old-behavior control: the normal full refresh can still repair the same input.
        // No panel is created, and a healthy candidate must not write again on refresh.
        coordinator.handleHardwareEvent()
        try #require(await rig.waitUntil { rig.observed.observedSleepDisabled == true && !coordinator.isBusy })
        #expect(coordinator.currentSnapshot.clamshellProtection == .protected)
        #expect(rig.writes.count == 2)
    }

    @Test @MainActor
    func healthyWatchOnlyReadsRootDomainAcrossSilentOpenUntilOff() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.setLid(closed: false, onAC: true)
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        #expect(rig.watchStarts == 1)
        rig.setLid(closed: true, onAC: true)
        coordinator.handleSessionLockChanged(true)
        let fullReadsAfterEdge = rig.fullReads

        try #require(await rig.waitUntil(timeout: .seconds(6)) {
            rig.rootReads >= 3 && rig.fullReads >= fullReadsAfterEdge + 2
        })
        #expect(rig.fullReads == fullReadsAfterEdge + 2, "Only the existing edge follow-ups take full snapshots")
        #expect(rig.watchStarts == 1)
        #expect(rig.writes.count == 1)
        #expect(rig.display.blackoutEnables == 1)
        #expect(rig.display.blackoutRestores == 0)
        #expect(rig.activeAssertions.isEmpty)

        rig.observed.lidClosed = false
        rig.observed.displayAsleep = false
        try #require(await rig.waitUntil(timeout: .seconds(5)) { !coordinator.currentSnapshot.isLidClosed })
        #expect(rig.display.blackoutRestores == 1)
        let rootReadsAfterOpen = rig.rootReads
        let fullReadsAfterOpen = rig.fullReads
        try #require(await rig.waitUntil(timeout: .seconds(6)) {
            rig.rootReads >= rootReadsAfterOpen + 3 && rig.fullReads >= fullReadsAfterOpen + 2
        })
        #expect(rig.fullReads == fullReadsAfterOpen + 2, "Opening still schedules only the two full edge snapshots")
        #expect(rig.watchStarts == 1, "Lid edges keep the same watch and activity")
        #expect(rig.watchEnds == 0)
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true)])
        #expect(rig.activeAssertions.isEmpty)
        #expect(rig.display.userActivityCount == 0)

        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && rig.observed.observedSleepDisabled == false })
        #expect(rig.watchEnds == 1)
        let rootReadsAfterOff = rig.rootReads
        try await Task.sleep(for: .milliseconds(1300))
        #expect(rig.rootReads == rootReadsAfterOff)
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true), .init(enabled: false, allowPrompt: true)])
        #expect(!rig.ownsSleepDisable)
    }

    @Test(arguments: [false, true]) @MainActor
    func silentLossWithoutAuthorizationStaysUnavailableAndDoesNotLoopWrites(lidClosed: Bool) async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        rig.setLid(closed: lidClosed, onAC: !lidClosed)
        try #require(await rig.waitUntil(timeout: .seconds(6)) { rig.rootReads >= 3 })

        rig.observed.sleepDisabledKernel = false
        rig.rejectEnable = true
        try #require(await rig.waitUntil(timeout: .seconds(5)) { rig.writes.count == 2 && !coordinator.isBusy })
        #expect(coordinator.currentSnapshot.clamshellProtection == .unavailable)
        #expect(coordinator.telemetry.observedSleepDisabled == false)
        #expect(coordinator.hasGuardSession)
        #expect(coordinator.logs.first?.isWarning == true)
        #expect(rig.writes.last == .init(enabled: true, allowPrompt: false))
        let readsAfterDenial = rig.rootReads
        try #require(await rig.waitUntil(timeout: .seconds(5)) { rig.rootReads >= readsAfterDenial + 2 })
        #expect(rig.writes.count == 2)
        #expect(rig.display.blackoutRestores == 0)
        #expect(rig.display.userActivityCount == 0)

        // An independently completed CLI Off can clear ownership even while the bit is already off.
        rig.ownsSleepDisable = false
        try #require(await rig.waitUntil(timeout: .seconds(5)) { rig.watchEnds == 1 })
        #expect(!coordinator.hasGuardSession)
        #expect(coordinator.currentSnapshot.clamshellProtection == .off)
        #expect(rig.writes.count == 2)
    }

    @Test @MainActor
    func missingLidReadIsNotAnOpenEdgeAndDoesNotAuthorizeRepair() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        rig.setLid(closed: true, onAC: false)
        try #require(await rig.waitUntil(timeout: .seconds(6)) { rig.rootReads >= 3 })

        rig.observed.observedLidClosed = nil
        rig.observed.observedSleepDisabled = nil
        try #require(await rig.waitUntil(timeout: .seconds(5)) { coordinator.telemetry.observedSleepDisabled == nil })
        #expect(coordinator.currentSnapshot.clamshellProtection == .unavailable)
        rig.observed.sleepDisabledKernel = false
        coordinator.handleHardwareEvent() // A coincident notification must not synthesize an open edge either.
        #expect(coordinator.currentSnapshot.isLidClosed)
        #expect(rig.watchEnds == 0)
        #expect(rig.display.blackoutRestores == 0)
        let readsWithMissingLid = rig.rootReads
        try #require(await rig.waitUntil(timeout: .seconds(5)) { rig.rootReads > readsWithMissingLid })
        #expect(rig.writes.count == 1)

        rig.observed.lidClosed = true
        try #require(await rig.waitUntil(timeout: .seconds(5)) { coordinator.isClamshellLocked && !coordinator.isBusy })
        #expect(rig.writes.last == .init(enabled: true, allowPrompt: false))
        #expect(rig.watchStarts == 1)
    }

    @Test(arguments: [false, true]) @MainActor
    func watchRetiresOnSleepDisableAndQuitAndRearmsOnlyNewSessions(lidClosed: Bool) async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.setLid(closed: lidClosed, onAC: !lidClosed)
        coordinator.toggleIdleKeepAwake()
        #expect(rig.watchStarts == 0, "Idle assertions alone must not start the clamshell watch")
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        #expect(rig.watchStarts == 1)

        coordinator.handleSystemWillSleep()
        #expect(rig.watchEnds == 1)
        rig.observed.sleepDisabledKernel = false
        try await Task.sleep(for: .milliseconds(1300))
        #expect(rig.rootReads == 0)
        #expect(rig.writes.count == 1)
        coordinator.handleSystemDidWake()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        #expect(rig.watchStarts == 2)
        #expect(rig.writes.last == .init(enabled: true, allowPrompt: false))

        coordinator.disableAll()
        try #require(await rig.waitUntil { !coordinator.isBusy && !coordinator.isClamshellLocked })
        #expect(rig.watchEnds == 2)
        #expect(rig.writes.last == .init(enabled: false, allowPrompt: true))
        #expect(rig.enforcedSleeps == 1)
        #expect(rig.activeAssertions.isEmpty)
        let readsBeforeReenable = rig.rootReads
        try await Task.sleep(for: .milliseconds(1300))
        #expect(rig.rootReads == readsBeforeReenable)
        #expect(rig.observed.observedSleepDisabled == false)
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        #expect(rig.watchStarts == 3)
        let readsBeforeQuit = rig.rootReads
        coordinator.stopForTermination()
        try await Task.sleep(for: .milliseconds(1300))
        #expect(rig.watchEnds == 3)
        #expect(rig.rootReads == readsBeforeQuit)
        #expect(rig.quitClears == 1)
        #expect(rig.observed.observedSleepDisabled == false)
        #expect(rig.writes.map(\.enabled) == [true, true, false, true])
        #expect(rig.display.userActivityCount == 0)
    }

    @Test @MainActor
    func exitZeroWithoutKernelConfirmationIsNotProtection() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.observed.sleepDisabledKernel = false
        rig.kernelUnknownAfterEnable = true
        coordinator.toggleRemoteReadyMode()
        try #require(await rig.waitUntil { !coordinator.isBusy })
        #expect(coordinator.currentSnapshot.clamshellProtection == .unavailable)
        #expect(coordinator.telemetry.observedSleepDisabled == nil)
        #expect(!coordinator.currentSnapshot.isClamshellLocked)
        #expect(coordinator.currentSnapshot.isIdleKeepAwakeActive)
        #expect(coordinator.logs.first?.isWarning == true)
        rig.setLid(closed: true, onAC: false)
        #expect(rig.writes.count == 1)
        #expect(rig.watchStarts == 0)
    }

    @Test @MainActor
    func denialOnRepairIsVisibleAndNotRetriedOnRepeatedSamples() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        rig.observed.sleepDisabledKernel = false
        rig.rejectEnable = true
        rig.setLid(closed: true, onAC: false)
        try #require(await rig.waitUntil { !coordinator.isBusy && rig.writes.count >= 2 })
        #expect(coordinator.currentSnapshot.clamshellProtection == .unavailable)
        #expect(!coordinator.currentSnapshot.isActive)
        #expect(coordinator.hasGuardSession)
        #expect(coordinator.logs.first?.isWarning == true)
        for _ in 0..<5 { coordinator.handleHardwareEvent() }
        #expect(!coordinator.isBusy)
        #expect(rig.writes.count == 2)
        #expect(rig.writes.last?.allowPrompt == false)
        rig.rejectEnable = false
        rig.setLid(closed: false, onAC: true)
        try #require(await rig.waitUntil { coordinator.currentSnapshot.clamshellProtection == .protected })
        #expect(rig.writes.count == 3)
    }

    @Test @MainActor
    func disableWhileEnableInFlightWinsAndDoesNotRearm() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.observed.sleepDisabledKernel = false
        rig.holdNextEnable = true
        coordinator.enableRemoteReadyMode(duration: .oneHour)
        try #require(await rig.waitUntil { rig.pendingEnable != nil })
        rig.setLid(closed: true, onAC: true)
        coordinator.disableAll()
        #expect(!coordinator.hasGuardSession)
        #expect(rig.activeAssertions.isEmpty)
        rig.finishPendingEnable()
        try #require(await rig.waitUntil { rig.writes.count == 2 && !coordinator.isBusy })
        #expect(rig.writes.map(\.enabled) == [true, false])
        #expect(rig.enforcedSleeps == 1)
        #expect(!coordinator.currentSnapshot.isClamshellLocked)
        #expect(rig.observed.observedSleepDisabled == false)
        rig.setLid(closed: false, onAC: true)
        rig.setLid(closed: true, onAC: false)
        #expect(rig.writes.count == 2)
        #expect(coordinator.expirationDate == nil)
    }

    @Test @MainActor
    func lowBatteryClearsBeforeAnyRepairAndStaysOffAfterPowerReturns() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.enableRemoteReadyMode(duration: .oneHour)
        try #require(await rig.waitUntil { coordinator.isClamshellLocked })
        rig.setLid(closed: true, onAC: true)
        rig.observed.isOnACPower = false
        rig.observed.batteryPercentage = coordinator.lowBatteryThreshold
        coordinator.handleHardwareEvent()
        try #require(await rig.waitUntil { !coordinator.isBusy && !coordinator.isClamshellLocked })
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true), .init(enabled: false, allowPrompt: false)])
        #expect(rig.display.blackoutRestores == 1)
        #expect(rig.activeAssertions.isEmpty)
        #expect(!coordinator.hasGuardSession)
        rig.setLid(closed: false, onAC: true)
        #expect(rig.writes.count == 2)
    }

    @Test @MainActor
    func silentOpenLidLossRechecksBatteryBeforeAnyRepair() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.setLid(closed: false, onAC: true)
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        try #require(await rig.waitUntil(timeout: .seconds(6)) { rig.rootReads >= 3 })

        // No hardware callback delivers the changed power source or charge.
        // The narrow root read must reach a full snapshot before attempting recovery.
        rig.observed.isOnACPower = false
        rig.observed.batteryPercentage = coordinator.lowBatteryThreshold
        rig.observed.sleepDisabledKernel = false
        try #require(await rig.waitUntil(timeout: .seconds(5)) { !coordinator.hasGuardSession && !coordinator.isBusy })
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true), .init(enabled: false, allowPrompt: false)])
        #expect(rig.observed.observedSleepDisabled == false && !rig.ownsSleepDisable)
        #expect(rig.watchEnds == 1)
        #expect(rig.activeAssertions.isEmpty)
        #expect(rig.display.userActivityCount == 0)
    }

    @Test @MainActor
    func expiryAlsoClearsLidOnlySessionWhenIdleWasTurnedOff() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.enableRemoteReadyMode(duration: .oneHour)
        try #require(await rig.waitUntil { coordinator.isClamshellLocked })
        coordinator.toggleIdleKeepAwake()
        let deadline = try #require(coordinator.expirationDate)
        #expect(rig.watchStarts == 1)
        coordinator.extendSession(by: -deadline.timeIntervalSinceNow - 1)
        try #require(await rig.waitUntil { rig.writes.count == 2 && !coordinator.isBusy })
        #expect(rig.writes.last == .init(enabled: false, allowPrompt: false))
        #expect(!coordinator.hasGuardSession)
        #expect(rig.watchEnds == 1)
        #expect(rig.observed.observedSleepDisabled == false && !rig.ownsSleepDisable)
        #expect(rig.activeAssertions.isEmpty)
    }

    @Test @MainActor
    func sleepDefersRepairAndWakeChecksKernelAgain() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.enableRemoteReadyMode(duration: .oneHour)
        try #require(await rig.waitUntil { coordinator.isClamshellLocked })
        coordinator.handleSystemWillSleep()
        rig.observed.sleepDisabledKernel = false
        rig.setLid(closed: true, onAC: false)
        #expect(!coordinator.isBusy)
        #expect(rig.writes.count == 1)
        #expect(!coordinator.isClamshellLocked)
        coordinator.handleSystemDidWake()
        try #require(await rig.waitUntil { coordinator.currentSnapshot.clamshellProtection == .protected })
        #expect(rig.writes.last == .init(enabled: true, allowPrompt: false))
    }

    @Test @MainActor
    func quitRestoresOnceAndIgnoresQueuedNotifications() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.enableRemoteReadyMode(duration: .oneHour)
        try #require(await rig.waitUntil { coordinator.isClamshellLocked })
        rig.setLid(closed: true, onAC: true)
        coordinator.stopForTermination()
        coordinator.stopForTermination()
        coordinator.handleSystemDidWake()
        rig.setLid(closed: true, onAC: false)
        #expect(rig.writes.count == 1)
        #expect(rig.quitClears == 1)
        #expect(rig.display.blackoutRestores == 1)
        #expect(rig.activeAssertions.isEmpty)
        #expect(!coordinator.currentSnapshot.isClamshellLocked)
        #expect(!coordinator.hasGuardSession)
        #expect(rig.observed.observedSleepDisabled == false)
    }

    @Test @MainActor
    func failedOffShowsObservedKernelAndCanBeRetriedManually() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.enableRemoteReadyMode()
        try #require(await rig.waitUntil { coordinator.isClamshellLocked })
        rig.rejectClear = true
        coordinator.disableAll()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.needsManualSleepRecovery })
        #expect(coordinator.currentSnapshot.isClamshellLocked)
        #expect(!coordinator.currentSnapshot.isIdleKeepAwakeActive)
        #expect(rig.enforcedSleeps == 0)
        rig.rejectClear = false
        coordinator.disableAll()
        try #require(await rig.waitUntil { !coordinator.isBusy && !coordinator.isClamshellLocked })
        #expect(!coordinator.needsManualSleepRecovery)
        #expect(rig.writes.map(\.enabled) == [true, false, false])
    }

    @Test @MainActor
    func explicitExternalStopDoesNotGetUndoneByLidEvents() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { coordinator.isClamshellLocked })
        rig.ownsSleepDisable = false
        rig.observed.sleepDisabledKernel = false
        rig.setLid(closed: true, onAC: false)
        #expect(!coordinator.hasGuardSession)
        #expect(rig.writes.count == 1)
    }

    @Test @MainActor
    func externalOffCompletingDuringSilentClosedLidReadMustRemainOff() async throws {
        let rig = ClamshellRig()
        let coordinator = rig.coordinator
        defer { rig.cleanup() }
        rig.setLid(closed: false, onAC: true)
        coordinator.toggleClamshellLock()
        try #require(await rig.waitUntil { !coordinator.isBusy && coordinator.isClamshellLocked })
        rig.setLid(closed: true, onAC: false, displayAsleep: true)
        // Wait out the two edge follow-ups so the change has no notification or stale edge read.
        try await Task.sleep(for: .milliseconds(2500))
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true)])
        #expect(rig.ownsSleepDisable)
        #expect(rig.observed.observedSleepDisabled == true)
        // Explicit Off is split in the real CLI: pmset changes the root domain first;
        // confirmed OFF then clears the shared marker. Hold any app write before its kernel effect.
        rig.holdNextEnable = true
        rig.observed.sleepDisabledKernel = false
        let repairQueued = await rig.waitUntil(timeout: .seconds(2)) { rig.pendingEnable != nil }
        #expect(rig.observed.observedSleepDisabled == false)
        // The explicit Off now returns success; no lid change, no reopening, and intent is not re-armed.
        rig.ownsSleepDisable = false
        rig.finishPendingEnable()
        try #require(await rig.waitUntil { !coordinator.isBusy })
        try await Task.sleep(for: .milliseconds(1200))
        print("Explicit external Off replay: prematureRepairQueued=\(repairQueued) writes=\(rig.writes.map(\.enabled)) " +
              "rootSleepDisabled=\(String(describing: rig.observed.observedSleepDisabled)) owner=\(rig.ownsSleepDisable) watchReads=\(rig.rootReads)")
        #expect(rig.writes == [.init(enabled: true, allowPrompt: true)], "An explicit Off must not be followed by a queued automatic On")
        #expect(rig.observed.observedSleepDisabled == false, "The kernel must remain OFF after a successful explicit stop")
        #expect(!rig.ownsSleepDisable, "Recovery must not reacquire ownership after explicit stop")
    }
}
