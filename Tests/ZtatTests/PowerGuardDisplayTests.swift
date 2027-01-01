// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import ZtatPowerGuard

@MainActor
final class PowerGuardTestDisplay: PowerGuardDisplay {
    var userActivityCount = 0
    var blackoutEnables = 0
    var blackoutRestores = 0

    func enableBlackout() -> Bool { blackoutEnables += 1; return true }
    func disableBlackout(retryOnFailure: Bool) -> Bool { blackoutRestores += 1; return true }
    func reconcileExternalBrightnessChange() -> Bool { false }
    func recoverFromCrashIfNeeded() -> Bool { false }
    func renewFramebufferWakeAssertion() { userActivityCount += 1 }
    func releaseFramebufferWakeAssertion() {}
}

@Suite("PowerGuard display events")
struct PowerGuardDisplayTests {
    @Test @MainActor
    func sleepingDisplayDoesNotDeclareUserActivityOnLidClose() {
        let display = PowerGuardTestDisplay()
        var observed = PowerGuardTelemetry()
        observed.sleepDisabledKernel = false
        var guardSystem = PowerGuardSystem(display: display, snapshot: { _ in observed },
                                          createIdleAssertion: { $0 ? 2 : 1 }, releaseIdleAssertion: { _ in })
        guardSystem.ownsSleepDisable = { false }
        guardSystem.stopClamshellWrites = { _ in (true, nil) }
        let suite = "PowerGuardDisplayTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = PowerGuardCoordinator(system: guardSystem, defaults: defaults)
        coordinator.activateForDuration(seconds: nil)
        defer { coordinator.disableAll() }
        #expect(coordinator.currentSnapshot.isIdleKeepAwakeActive)

        observed.lidClosed = true
        observed.displayAsleep = true
        coordinator.handleScreensDidSleep()

        #expect(coordinator.currentSnapshot.isLidClosed)
        #expect(coordinator.currentSnapshot.isDisplayAsleep)
        #expect(coordinator.currentSnapshot.isIdleKeepAwakeActive)
        #expect(display.userActivityCount == 0, "A screen-off event must not wake the display by impersonating local activity")
    }

    @Test @MainActor
    func manualLockReleasesDisplayHoldAndWakeDoesNotReacquireItUntilUnlock() {
        let display = PowerGuardTestDisplay()
        var observed = PowerGuardTelemetry()
        observed.sleepDisabledKernel = false
        var holds = Set<UInt32>()
        let system = PowerGuardSystem(display: display, snapshot: { _ in observed }, isSessionLocked: { false },
                                      createIdleAssertion: { display in
            let id: UInt32 = display ? 2 : 1
            holds.insert(id)
            return id
        }, releaseIdleAssertion: { _ = holds.remove($0) }, ownsSleepDisable: { false }, stopClamshellWrites: { _ in (true, nil) })
        let suite = "PowerGuardDisplayTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let coordinator = PowerGuardCoordinator(system: system, defaults: defaults)
        defer {
            coordinator.stopForTermination()
            defaults.removePersistentDomain(forName: suite)
        }
        coordinator.activateForDuration(seconds: nil)
        #expect(holds == [1, 2])
        coordinator.handleSessionLockChanged(true)
        #expect(holds == [1])
        // A system wake may occur while the macOS lock screen is still present.
        coordinator.handleSystemWillSleep()
        coordinator.handleSystemDidWake()
        #expect(holds == [1])
        observed.displayAsleep = true
        coordinator.handleScreensDidSleep()
        coordinator.handleSessionLockChanged(false)
        #expect(holds == [1])
        observed.displayAsleep = false
        coordinator.refreshTelemetry()
        #expect(holds == [1, 2])
        #expect(display.userActivityCount == 0)
    }
}
