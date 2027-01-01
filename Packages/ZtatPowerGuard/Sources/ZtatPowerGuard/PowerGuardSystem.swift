// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation
import IOKit.pwr_mgt

@MainActor
protocol PowerGuardDisplay: AnyObject {
    func enableBlackout() -> Bool
    func disableBlackout(retryOnFailure: Bool) -> Bool
    func reconcileExternalBrightnessChange() -> Bool
    func recoverFromCrashIfNeeded() -> Bool
}

extension DisplayBlackoutEngine: PowerGuardDisplay {}

/// Operating-system effects of the coordinator, replaceable for event replay without touching power settings.
@MainActor
struct PowerGuardSystem {
    var display: any PowerGuardDisplay = DisplayBlackoutEngine.shared
    var snapshot: (Bool) -> PowerGuardTelemetry = {
        HardwarePowerProbe.shared.snapshot(passwordlessSudoReady: $0)
    }
    var readClamshellState: () -> (lidClosed: Bool?, sleepDisabled: Bool?) = {
        HardwarePowerProbe.shared.readRootDomainObservation()
    }
    var beginClamshellWatchActivity: () -> () -> Void = {
        let process = ProcessInfo.processInfo
        // Keep this user-requested monitor eligible to run when the app isn't visible.
        // Do not hold either kind of idle sleep or opt out of process termination.
        let options = ProcessInfo.ActivityOptions.userInitiatedAllowingIdleSystemSleep
            .subtracting([.automaticTerminationDisabled, .suddenTerminationDisabled])
        let activity = process.beginActivity(options: options, reason: "ztat closed-lid protection monitor")
        return { process.endActivity(activity) }
    }
    var isSessionLocked: () -> Bool = {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true else { return true }
        return session["CGSSessionScreenIsLocked"] as? Bool == true
    }
    var createIdleAssertion: (_ display: Bool) -> IOPMAssertionID = { display in
        var id: IOPMAssertionID = 0
        let type = display ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
        let name = display ? "ztat PowerGuard Display Keep-Awake" : "ztat PowerGuard System Keep-Awake"
        let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
        return result == kIOReturnSuccess ? id : 0
    }
    var releaseIdleAssertion: (IOPMAssertionID) -> Void = { _ = IOPMAssertionRelease($0) }
    var ownsSleepDisable: () -> Bool = { PowerGuardDefaults.store.bool(forKey: PowerGuardDefaultsKey.sleepDisabledOwned) }
    var isClamshellSessionCurrent: (UUID) -> Bool = { ClamshellSudoEngine.shared.isClamshellSessionCurrent($0) }
    var writeSleepDisabled: (ClamshellChange, _ allowPrompt: Bool) async -> ClamshellChangeResult = {
        await ClamshellSudoEngine.shared.setSleepDisabled($0, allowInteractivePrompt: $1)
    }
    var stopClamshellWrites: (_ restore: Bool) -> (success: Bool, error: String?) = {
        ClamshellSudoEngine.shared.finishClamshellForTermination(restore: $0)
    }
    var enforceLidSleepIfClosed: () -> Void = { HardwarePowerProbe.shared.enforceLidSleepIfClosed() }
}
