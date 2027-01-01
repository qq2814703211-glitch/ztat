// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import Carbon
import Combine
import Foundation
import IOKit.pwr_mgt
import ZtatCore

/// Authoritative @MainActor coordinator for ztat's unified Keep-Awake, Clamshell Lock,
/// Physical 0% Blackout, Low-Battery Protection, and Diagnostics.
@MainActor
public final class PowerGuardCoordinator: ObservableObject, ZtatPowerGuardControlling {
    public static let shared = PowerGuardCoordinator()

    // MARK: - Published State
    @Published public private(set) var isIdleKeepAwakeActive: Bool = false
    @Published public private(set) var isClamshellLocked: Bool = false
    @Published public private(set) var isBlackoutActive: Bool = false
    public var isBusy: Bool { clamshellWrite != nil || isUpdatingSudoers }
    @Published private var isUpdatingSudoers = false
    @Published private var clamshellWrite: ClamshellWrite?
    @Published private var wantsClamshellLock = false
    @Published public private(set) var expirationDate: Date? = nil
    @Published public private(set) var telemetry = PowerGuardTelemetry()
    @Published public private(set) var logs: [PowerGuardLogEntry] = []
    @Published public private(set) var toastMessage: String? = nil
    @Published public private(set) var needsManualSleepRecovery: Bool = false

    // MARK: - Persisted Preferences
    @Published public var selectedDuration: PowerGuardDuration {
        didSet { defaults.set(selectedDuration.rawValue, forKey: PowerGuardDefaultsKey.selectedDuration) }
    }
    @Published public var keepFramebufferAwake: Bool {
        didSet {
            defaults.set(keepFramebufferAwake, forKey: PowerGuardDefaultsKey.keepFramebufferAwake)
            reconcileDisplayAssertion()
        }
    }
    @Published public var allowDisplaySleep: Bool {
        didSet {
            defaults.set(allowDisplaySleep, forKey: PowerGuardDefaultsKey.allowDisplaySleep)
            reconcileDisplayAssertion()
        }
    }
    @Published public var autoDimOnLidClose: Bool {
        didSet { defaults.set(autoDimOnLidClose, forKey: PowerGuardDefaultsKey.autoDimOnLidClose) }
    }
    @Published public var lowBatteryAutoRestore: Bool {
        didSet { defaults.set(lowBatteryAutoRestore, forKey: PowerGuardDefaultsKey.lowBatteryAutoRestore) }
    }
    @Published public var lowBatteryThreshold: Int {
        didSet { defaults.set(lowBatteryThreshold, forKey: PowerGuardDefaultsKey.lowBatteryThreshold) }
    }
    @Published public var restoreSleepOnQuit: Bool {
        didSet { defaults.set(restoreSleepOnQuit, forKey: PowerGuardDefaultsKey.restoreSleepOnQuit) }
    }

    public var isAnyGuardActive: Bool {
        isIdleKeepAwakeActive || isClamshellLocked || isBlackoutActive
    }

    public var hasGuardSession: Bool { isAnyGuardActive || wantsClamshellLock }

    public var clamshellProtection: ZtatClamshellProtection {
        if isClamshellLocked { return .protected }
        if wantsClamshellLock { return clamshellWrite?.enabled == true ? .checking : .unavailable }
        return telemetry.observedSleepDisabled == nil ? .unknown : .off
    }

    // MARK: - Private Engine State
    private let system: PowerGuardSystem
    private let defaults: UserDefaults
    private var systemSleepAssertionID: IOPMAssertionID = 0
    private var displaySleepAssertionID: IOPMAssertionID = 0
    private var expirationTimer: Timer?
    private var visibleTelemetryTimer: Timer?
    private var toastDismissTask: Task<Void, Never>?
    private var localKeyMonitor: Any?
    private var blackoutHotKeyRef: EventHotKeyRef?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultCenterObservers: [NSObjectProtocol] = []
    private var sessionObservers: [NSObjectProtocol] = []
    private var sessionLocked = false
    private var isPanelVisible = false
    private var started = false
    private var didAutoDimForLid = false
    private var terminating = false
    private var systemSleeping = false
    private var verifiedClamshellSession: UUID?
    private var attemptedRepair = false
    private var pendingClamshellWrite: ClamshellWrite?
    private var postHardwareCheck: Task<Void, Never>?
    private var clamshellWatch: Task<Void, Never>?
    private var endClamshellWatchActivity: (() -> Void)?

    private struct ClamshellWrite: Equatable {
        let change: ClamshellChange
        let allowPrompt: Bool
        var enforceLidSleep = false

        var enabled: Bool { change.enabled }
        var repair: Bool { if case .repair = change { true } else { false } }
    }

    private static var hotKeyHandlerRef: EventHandlerRef?

    init(system: PowerGuardSystem = PowerGuardSystem(), defaults: UserDefaults = PowerGuardDefaults.store) {
        self.system = system
        self.defaults = defaults
        let d = defaults
        let savedDur = d.object(forKey: PowerGuardDefaultsKey.selectedDuration) as? TimeInterval ?? PowerGuardDuration.infinite.rawValue
        self.selectedDuration = PowerGuardDuration(rawValue: savedDur) ?? .infinite
        self.keepFramebufferAwake = d.object(forKey: PowerGuardDefaultsKey.keepFramebufferAwake) as? Bool ?? true
        self.allowDisplaySleep = d.object(forKey: PowerGuardDefaultsKey.allowDisplaySleep) as? Bool ?? false
        self.autoDimOnLidClose = d.object(forKey: PowerGuardDefaultsKey.autoDimOnLidClose) as? Bool ?? true
        self.lowBatteryAutoRestore = d.object(forKey: PowerGuardDefaultsKey.lowBatteryAutoRestore) as? Bool ?? true
        self.lowBatteryThreshold = d.object(forKey: PowerGuardDefaultsKey.lowBatteryThreshold) as? Int ?? 20
        self.restoreSleepOnQuit = d.object(forKey: PowerGuardDefaultsKey.restoreSleepOnQuit) as? Bool ?? true
        self.telemetry.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    // MARK: - Lifecycle

    public func start() {
        guard !started, !terminating else { return }
        started = true
        ZtatPowerGuardRegistry.shared.register(self)

        recoverFromUncleanExitIfNeeded()

        HardwarePowerProbe.shared.startObserving { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleHardwareEvent()
            }
        }

        installWorkspaceObservers()
        refreshTelemetry()

        Task { [weak self] in
            let ready = await ClamshellSudoEngine.shared.refreshPasswordlessSudoStatus()
            let pm = await ClamshellSudoEngine.shared.readPowerModeState()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.telemetry.isPasswordlessSudoReady = ready
                self.telemetry.isClamshellSudoLegacyOnly = ClamshellSudoEngine.shared.isClamshellSudoLegacyOnlyCached()
                self.telemetry.isLowPowerMode = pm.lowPower
                self.telemetry.isHighPowerMode = pm.highPower
                self.telemetry.supportsHighPowerMode = pm.supportsHighPower
                self.publishSnapshot()
            }
        }
        appendLog(ZtatL10n.tr("电源守护引擎已启动", "PowerGuard engine started"))
    }

    public func stopForTermination() {
        guard !terminating else { return }
        terminating = true
        let explicitStopPending = pendingClamshellWrite?.enabled == false || clamshellWrite?.enabled == false
        let restoreClamshell = explicitStopPending || (restoreSleepOnQuit && (clamshellWrite?.enabled == true
            || needsManualSleepRecovery || system.ownsSleepDisable()))
        cancelClamshellIntent()
        toastDismissTask?.cancel()
        if started { HardwarePowerProbe.shared.stopObserving() }
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        for obs in defaultCenterObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        defaultCenterObservers.removeAll()
        for obs in sessionObservers {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        sessionObservers.removeAll()
        scheduleExpiration(nil)
        visibleTelemetryTimer?.invalidate()
        visibleTelemetryTimer = nil
        removeBlackoutRecoveryHooks()

        if isBlackoutActive || didAutoDimForLid {
            _ = system.display.disableBlackout(retryOnFailure: false)
            isBlackoutActive = false
            didAutoDimForLid = false
        }
        releaseIdleAssertions()

        let cleanup = system.stopClamshellWrites(restoreClamshell)
        clamshellWrite = nil
        let observed = system.snapshot(telemetry.isPasswordlessSudoReady).observedSleepDisabled
        telemetry.observedSleepDisabled = observed
        isClamshellLocked = observed == true
        if restoreClamshell {
            needsManualSleepRecovery = observed != false || !cleanup.success
            if needsManualSleepRecovery {
                let detail = cleanup.error ?? "pmset did not confirm restoration"
                ZtatLog.powerGuard.error("Clamshell cleanup at quit failed: \(detail, privacy: .public)")
            }
        }
    }

    public func setPanelVisible(_ visible: Bool) {
        guard !terminating, isPanelVisible != visible else { return }
        isPanelVisible = visible
        visibleTelemetryTimer?.invalidate()
        visibleTelemetryTimer = nil

        if visible {
            refreshTelemetry()
            Task { [weak self] in
                let ready = await ClamshellSudoEngine.shared.refreshPasswordlessSudoStatus()
                let pm = await ClamshellSudoEngine.shared.readPowerModeState()
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.telemetry.isPasswordlessSudoReady = ready
                    self.telemetry.isClamshellSudoLegacyOnly = ClamshellSudoEngine.shared.isClamshellSudoLegacyOnlyCached()
                    self.telemetry.isLowPowerMode = pm.lowPower
                    self.telemetry.isHighPowerMode = pm.highPower
                    self.telemetry.supportsHighPowerMode = pm.supportsHighPower
                    self.publishSnapshot()
                }
            }
            let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshTelemetry()
                }
            }
            t.tolerance = 0.5
            RunLoop.main.add(t, forMode: .common)
            visibleTelemetryTimer = t
        }
    }

    // MARK: - ZtatPowerGuardControlling

    public var currentSnapshot: ZtatPowerGuardSnapshot {
        let remaining: TimeInterval? = expirationDate.map { max(0, $0.timeIntervalSinceNow) }
        let label: String
        if needsManualSleepRecovery {
            label = ZtatL10n.tr("合盖休眠未恢复", "Restore clamshell sleep")
        } else if clamshellProtection == .unavailable {
            label = isIdleKeepAwakeActive
                ? ZtatL10n.tr("仅空闲保活 · 合盖未确认", "Idle only · lid unconfirmed")
                : ZtatL10n.tr("合盖保护未确认", "Clamshell protection unconfirmed")
        } else if clamshellProtection == .checking {
            label = ZtatL10n.tr("正在确认合盖保护", "Checking clamshell protection")
        } else if isBlackoutActive {
            label = ZtatL10n.tr("熄屏挂机 0%", "Blackout 0%")
        } else if isClamshellLocked && isIdleKeepAwakeActive {
            label = ZtatL10n.tr("合盖+关屏不休眠", "Remote-Ready")
        } else if isClamshellLocked {
            label = ZtatL10n.tr("合盖不休眠", "Clamshell Lock")
        } else if isIdleKeepAwakeActive {
            label = ZtatL10n.tr("仅防空闲休眠", "Idle keep-awake only")
        } else {
            label = ZtatL10n.tr("系统默认休眠", "Default Sleep")
        }
        return ZtatPowerGuardSnapshot(
            isActive: isAnyGuardActive,
            isIdleKeepAwakeActive: isIdleKeepAwakeActive,
            isClamshellLocked: isClamshellLocked,
            isBlackoutActive: isBlackoutActive,
            isLidClosed: telemetry.lidClosed,
            isDisplayAsleep: telemetry.displayAsleep,
            isOnACPower: telemetry.isOnACPower,
            isCharging: telemetry.isCharging,
            batteryPercentage: telemetry.batteryPercentage,
            remainingSeconds: remaining,
            expirationDate: expirationDate,
            summaryLabel: label,
            isLowPowerMode: telemetry.isLowPowerMode,
            isHighPowerMode: telemetry.isHighPowerMode,
            supportsHighPowerMode: telemetry.supportsHighPowerMode,
            isPasswordlessSudoReady: telemetry.isPasswordlessSudoReady,
            clamshellProtection: clamshellProtection
        )
    }

    public func refreshPowerModes() async {
        let pm = await ClamshellSudoEngine.shared.readPowerModeState()
        telemetry.isLowPowerMode = pm.lowPower
        telemetry.isHighPowerMode = pm.highPower
        telemetry.supportsHighPowerMode = pm.supportsHighPower
        publishSnapshot()
    }

    public func readLowPowerMode() async -> Bool {
        let pm = await ClamshellSudoEngine.shared.readPowerModeState()
        telemetry.isLowPowerMode = pm.lowPower
        telemetry.isHighPowerMode = pm.highPower
        telemetry.supportsHighPowerMode = pm.supportsHighPower
        publishSnapshot()
        return pm.lowPower
    }

    public func readHighPowerModeSupport() async -> Bool {
        let pm = await ClamshellSudoEngine.shared.readPowerModeState()
        telemetry.supportsHighPowerMode = pm.supportsHighPower
        telemetry.isHighPowerMode = pm.highPower
        publishSnapshot()
        return pm.supportsHighPower
    }

    public func readHighPowerMode() async -> Bool {
        let pm = await ClamshellSudoEngine.shared.readPowerModeState()
        telemetry.isHighPowerMode = pm.highPower
        telemetry.isLowPowerMode = pm.lowPower
        telemetry.supportsHighPowerMode = pm.supportsHighPower
        publishSnapshot()
        return pm.highPower
    }

    public func setLowPowerMode(
        _ enabled: Bool,
        allowInteractivePrompt: Bool = true
    ) async -> (success: Bool, observed: Bool, error: String?) {
        let res = await ClamshellSudoEngine.shared.setLowPowerMode(enabled, allowInteractivePrompt: allowInteractivePrompt)
        let pm = await ClamshellSudoEngine.shared.readPowerModeState()
        telemetry.isLowPowerMode = pm.lowPower
        telemetry.isHighPowerMode = pm.highPower
        telemetry.supportsHighPowerMode = pm.supportsHighPower
        if res.success {
            appendLog(
                pm.lowPower
                    ? ZtatL10n.tr("已开启低电量模式", "Low Power Mode enabled")
                    : ZtatL10n.tr("已关闭低电量模式", "Low Power Mode disabled")
            )
        } else if let err = res.error {
            appendLog(ZtatL10n.tr("切换低电量模式失败：\(err)", "Failed to switch Low Power Mode: \(err)"), isWarning: true)
        }
        publishSnapshot()
        return (res.success, pm.lowPower, res.error)
    }

    public func setHighPowerMode(
        _ enabled: Bool,
        allowInteractivePrompt: Bool = true
    ) async -> (success: Bool, observed: Bool, error: String?) {
        let res = await ClamshellSudoEngine.shared.setHighPowerMode(enabled, allowInteractivePrompt: allowInteractivePrompt)
        let pm = await ClamshellSudoEngine.shared.readPowerModeState()
        telemetry.isLowPowerMode = pm.lowPower
        telemetry.isHighPowerMode = pm.highPower
        telemetry.supportsHighPowerMode = pm.supportsHighPower
        if res.success {
            appendLog(
                pm.highPower
                    ? ZtatL10n.tr("已开启高能耗模式", "High Power Mode enabled")
                    : ZtatL10n.tr("已关闭高能耗模式", "High Power Mode disabled")
            )
        } else if let err = res.error {
            appendLog(ZtatL10n.tr("切换高能耗模式失败：\(err)", "Failed to switch High Power Mode: \(err)"), isWarning: true)
        }
        publishSnapshot()
        return (res.success, pm.highPower, res.error)
    }

    public func installPasswordlessSudoers() async -> (success: Bool, error: String?) {
        let res = await ClamshellSudoEngine.shared.installPasswordlessSudoers()
        let ready = await ClamshellSudoEngine.shared.refreshPasswordlessSudoStatus()
        telemetry.isPasswordlessSudoReady = ready
        telemetry.isClamshellSudoLegacyOnly = ClamshellSudoEngine.shared.isClamshellSudoLegacyOnlyCached()
        if res.success {
            appendLog(ZtatL10n.tr("已安装统一免密 pmset 规则（合盖锁 + 低/高能耗模式）", "Installed unified passwordless pmset rule (clamshell + power modes)"))
            showToast(ZtatL10n.tr("免密规则已就绪", "Passwordless power rule ready"))
        } else if let err = res.error {
            appendLog(ZtatL10n.tr("免密规则安装失败：\(err)", "Failed to install sudoers rule: \(err)"), isWarning: true)
        }
        publishSnapshot()
        return res
    }

    public func toggleRemoteReadyMode() {
        if hasGuardSession {
            disableAll()
        } else {
            enableRemoteReadyMode(duration: selectedDuration)
        }
    }

    public func activateForDuration(seconds: TimeInterval?) {
        if let seconds, seconds > 0 {
            enableIdleKeepAwake(expiration: Date().addingTimeInterval(seconds))
        } else {
            enableIdleKeepAwake(expiration: nil)
        }
    }

    public func extendSession(by seconds: TimeInterval) {
        let base = expirationDate ?? Date()
        let next = base.addingTimeInterval(seconds)
        scheduleExpiration(next)
        appendLog(ZtatL10n.tr("已延长保活时长", "Extended keep-awake session"))
        publishSnapshot()
    }

    // MARK: - Primary User Actions

    public func enableRemoteReadyMode(duration: PowerGuardDuration? = nil) {
        guard !terminating else { return }
        let chosen = duration ?? selectedDuration
        selectedDuration = chosen
        let exp: Date? = chosen == .infinite ? nil : Date().addingTimeInterval(chosen.rawValue)
        enableIdleKeepAwake(expiration: exp)
        setClamshellLock(true)
    }

    public func disableAll() { disableAll(allowPrompt: true) }

    private func disableAll(allowPrompt: Bool) {
        guard !terminating else { return }
        let hadClamshellSession = wantsClamshellLock
        cancelClamshellIntent()
        expirationTimer?.invalidate()
        expirationTimer = nil
        expirationDate = nil

        if isBlackoutActive || didAutoDimForLid {
            _ = system.display.disableBlackout(retryOnFailure: true)
            isBlackoutActive = false
            didAutoDimForLid = false
            removeBlackoutRecoveryHooks()
        }
        releaseIdleAssertions()
        refreshTelemetry(reconcileSession: false)

        if clamshellWrite?.enabled == true || isClamshellLocked || needsManualSleepRecovery
            || system.ownsSleepDisable()
            || (hadClamshellSession && telemetry.observedSleepDisabled == nil) {
            requestClamshellWrite(ClamshellWrite(change: .disable, allowPrompt: allowPrompt, enforceLidSleep: true))
        } else if allowPrompt {
            showToast(telemetry.observedSleepDisabled == false
                ? ZtatL10n.tr("已恢复系统默认休眠策略", "Restored default macOS sleep policy")
                : ZtatL10n.tr("空闲保活已结束；无法确认合盖状态", "Idle hold stopped; clamshell state unknown"))
        }
    }

    public func toggleIdleKeepAwake() {
        guard !terminating else { return }
        if isIdleKeepAwakeActive {
            releaseIdleAssertions()
            if !wantsClamshellLock { scheduleExpiration(nil) }
            reconcileDisplayAssertion()
            appendLog(ZtatL10n.tr("已关闭空闲防休眠断言", "Disabled idle sleep assertions"))
            publishSnapshot()
        } else {
            let exp: Date? = selectedDuration == .infinite ? nil : Date().addingTimeInterval(selectedDuration.rawValue)
            enableIdleKeepAwake(expiration: exp)
        }
    }

    public func toggleClamshellLock() {
        guard !isBusy else { return }
        setClamshellLock(!isClamshellLocked)
    }

    public func setClamshellLock(_ enabled: Bool, enforceLidSleepAfter: Bool = false) {
        guard !terminating else { return }
        let change: ClamshellChange
        if enabled {
            refreshTelemetry(reconcileSession: false)
            guard !cutOffGuardIfNeeded() else { return }
            // Coalesce an identical in-flight On unless the user ended that intent.
            if wantsClamshellLock,
               let previous = pendingClamshellWrite ?? clamshellWrite,
               case .enable = previous.change {
                change = previous.change
            } else {
                change = .enable(UUID())
            }
            // Re-confirming an existing On must not discard its watch just
            // because the redundant write is denied. The commit returns the
            // actual generation when it succeeds; Off revokes the old one.
            wantsClamshellLock = true
            attemptedRepair = false
        } else {
            cancelClamshellIntent()
            change = .disable
        }
        requestClamshellWrite(.init(change: change, allowPrompt: true, enforceLidSleep: enforceLidSleepAfter))
    }

    private func cancelClamshellIntent() {
        wantsClamshellLock = false
        verifiedClamshellSession = nil
        attemptedRepair = false
        // Off must supersede a pending on, even if neither write has changed the kernel yet.
        pendingClamshellWrite = nil
        postHardwareCheck?.cancel()
        postHardwareCheck = nil
        stopClamshellWatch()
    }

    private func requestClamshellWrite(_ request: ClamshellWrite) {
        if let inFlight = clamshellWrite {
            pendingClamshellWrite = inFlight == request ? nil : request
            publishSnapshot()
            return
        }
        clamshellWrite = request
        publishSnapshot()
        let write = system.writeSleepDisabled
        Task { [weak self] in
            guard self?.terminating == false else { return }
            let result = await write(request.change, request.allowPrompt)
            self?.finishClamshellWrite(request, result: result)
        }
    }

    private func finishClamshellWrite(_ request: ClamshellWrite, result: ClamshellChangeResult) {
        guard !terminating else { return }
        refreshTelemetry(reconcileSession: false)
        clamshellWrite = nil
        if let next = pendingClamshellWrite {
            pendingClamshellWrite = nil
            requestClamshellWrite(next)
            return
        }
        let session = request.repair ? request.change.session : result.enabledSession
        if request.enabled,
           result == .superseded || (result.confirmed && session.map(system.isClamshellSessionCurrent) != true) {
            cancelClamshellIntent()
            refreshTelemetry()
            return
        }
        let confirmed = result.confirmed && telemetry.observedSleepDisabled == request.enabled
        if confirmed {
            needsManualSleepRecovery = false
            if request.enabled, wantsClamshellLock {
                verifiedClamshellSession = session
                if !request.repair { verifyAfterHardwareChange() }
                appendLog(request.repair
                    ? ZtatL10n.tr("已重新确认合盖保护", "Clamshell protection restored and verified")
                    : ZtatL10n.tr("内核已确认合盖不休眠", "Kernel confirmed clamshell protection"))
                if request.repair { ZtatLog.powerGuard.notice("Automatic clamshell repair confirmed: SleepDisabled=ON") }
                if request.allowPrompt { showToast(ZtatL10n.tr("合盖不休眠已开启", "Clamshell keep-awake enabled")) }
            } else if !request.enabled {
                appendLog(ZtatL10n.tr("内核已确认恢复合盖休眠", "Kernel confirmed clamshell sleep restored"))
                if request.allowPrompt { showToast(ZtatL10n.tr("已解除合盖不休眠锁", "Clamshell lock disabled")) }
                if request.enforceLidSleep { system.enforceLidSleepIfClosed() }
            }
        } else {
            if let previous = verifiedClamshellSession, !system.isClamshellSessionCurrent(previous) {
                verifiedClamshellSession = nil
            }
            if !request.enabled || result.requiresCleanup { needsManualSleepRecovery = true }
            let message = result.legacyResult.error ?? ZtatL10n.tr("内核读回与请求不一致", "Kernel readback did not match the request")
            appendLog(ZtatL10n.tr("合盖保护未确认：\(message)", "Clamshell change not confirmed: \(message)"), isWarning: true)
            if request.repair { ZtatLog.powerGuard.notice("Automatic clamshell repair not confirmed by write and readback") }
            if request.allowPrompt { showToast(ZtatL10n.tr("合盖状态未确认，请检查授权和电源状态", "Clamshell state unconfirmed; check permissions and power state")) }
        }
        if !cutOffGuardIfNeeded() {
            updateClamshellWatch()
            publishSnapshot()
        }
    }

    public func toggleBlackoutMode() {
        guard !terminating else { return }
        if isBlackoutActive {
            _ = system.display.disableBlackout(retryOnFailure: true)
            isBlackoutActive = false
            removeBlackoutRecoveryHooks()
            appendLog(ZtatL10n.tr("已退出物理熄屏并恢复屏幕亮度", "Exited physical blackout and restored brightness"))
            showToast(ZtatL10n.tr("已恢复屏幕亮度", "Display brightness restored"))
            refreshTelemetry()
            publishSnapshot()
            return
        }

        if !defaults.bool(forKey: PowerGuardDefaultsKey.hasShownBlackoutGuide) {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = ZtatL10n.tr("即将开启物理熄屏挂机 (背光 0%)", "Enable Physical Blackout (0% Backlight)?")
            alert.informativeText = ZtatL10n.tr(
                "仅将内建屏幕背光调至 0%，不会模拟输入或唤醒已睡眠的显示器。远程画面取决于 macOS 当前显示状态。\n\n按 Esc、⌘⌥B 或键盘亮度增键 (F2) 可恢复亮度。",
                "Dims only the built-in backlight to 0%, without simulating input or waking sleeping displays. Remote video depends on macOS display state.\n\nPress Esc, ⌘⌥B, or Brightness Up (F2) to restore brightness."
            )
            alert.addButton(withTitle: ZtatL10n.tr("立即熄屏", "Enable Blackout"))
            alert.addButton(withTitle: ZtatL10n.tr("取消", "Cancel"))
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            defaults.set(true, forKey: PowerGuardDefaultsKey.hasShownBlackoutGuide)
        }

        // Automatically ensure idle keep-awake is active during blackout
        if !isIdleKeepAwakeActive {
            let exp: Date? = selectedDuration == .infinite ? nil : Date().addingTimeInterval(selectedDuration.rawValue)
            enableIdleKeepAwake(expiration: exp)
        }

        if didAutoDimForLid || system.display.enableBlackout() {
            didAutoDimForLid = false
            isBlackoutActive = true
            installBlackoutRecoveryHooks()
            appendLog(ZtatL10n.tr("已开启物理熄屏挂机 (0% 背光，按 Esc/⌘⌥B/F2 恢复)", "Physical blackout active (press Esc/⌘⌥B/F2 to restore)"))
            showToast(ZtatL10n.tr("物理熄屏已开启 · 按 Esc 或 F2 恢复", "Blackout active · Esc or F2 to restore"))
        } else {
            appendLog(ZtatL10n.tr("无法调节当前显示器背光亮度", "Unable to adjust built-in display backlight"), isWarning: true)
            showToast(ZtatL10n.tr("当前显示器不支持背光控制", "Display backlight control unsupported"))
        }
        refreshTelemetry()
        publishSnapshot()
    }

    public func togglePasswordlessSudo() {
        guard !isBusy else { return }
        isUpdatingSudoers = true
        let currentlyReady = telemetry.isPasswordlessSudoReady
        Task { [weak self] in
            let res = currentlyReady
                ? await ClamshellSudoEngine.shared.removePasswordlessSudoers()
                : await ClamshellSudoEngine.shared.installPasswordlessSudoers()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isUpdatingSudoers = false
                if res.success {
                    self.telemetry.isPasswordlessSudoReady = !currentlyReady
                    self.appendLog(
                        currentlyReady
                            ? ZtatL10n.tr("已移除免密 pmset 授权规则", "Removed passwordless pmset rule")
                            : ZtatL10n.tr("已配置最小权限免密 pmset 规则 (#uid)", "Installed least-privilege passwordless pmset rule (#uid)")
                    )
                    self.showToast(currentlyReady ? ZtatL10n.tr("已移除免密规则", "Passwordless rule removed") : ZtatL10n.tr("免密切换已就绪", "Passwordless switching ready"))
                } else {
                    self.appendLog(ZtatL10n.tr("免密规则操作失败：\(res.error ?? "")", "Sudoers update failed: \(res.error ?? "")"), isWarning: true)
                }
            }
        }
    }

    public func setDuration(_ duration: PowerGuardDuration) {
        selectedDuration = duration
        if hasGuardSession {
            let exp: Date? = duration == .infinite ? nil : Date().addingTimeInterval(duration.rawValue)
            scheduleExpiration(exp)
            publishSnapshot()
        }
    }

    public func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Internal Assertion & Event Handling

    private func enableIdleKeepAwake(expiration: Date?) {
        guard !terminating else { return }
        refreshIdleAssertions()
        scheduleExpiration(expiration)
        refreshTelemetry()
        if isIdleKeepAwakeActive {
            appendLog(ZtatL10n.tr("已开启防空闲休眠", "Idle sleep assertion is active"))
        }
    }

    private func refreshIdleAssertions() {
        releaseIdleAssertions()
        systemSleepAssertionID = system.createIdleAssertion(false)
        isIdleKeepAwakeActive = systemSleepAssertionID != 0
    }

    private func releaseIdleAssertions() {
        if systemSleepAssertionID != 0 {
            system.releaseIdleAssertion(systemSleepAssertionID)
            systemSleepAssertionID = 0
        }
        if displaySleepAssertionID != 0 {
            system.releaseIdleAssertion(displaySleepAssertionID)
            displaySleepAssertionID = 0
        }
        isIdleKeepAwakeActive = false
    }

    private func scheduleExpiration(_ date: Date?) {
        expirationTimer?.invalidate()
        expirationTimer = nil
        expirationDate = date
        guard let date else { return }
        let t = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.expirationDate == date else { return }
                _ = self.cutOffGuardIfNeeded()
            }
        }
        t.tolerance = 1.0
        RunLoop.main.add(t, forMode: .common)
        expirationTimer = t
    }

    private func reconcileDisplayAssertion() {
        // This assertion can keep an already awake display from idling, but cannot wake it.
        // A closed lid, a sleeping display and a locked session are not user activity.
        let wantsDisplayHold = isBlackoutActive ? keepFramebufferAwake : (isIdleKeepAwakeActive && !allowDisplaySleep)
        let shouldHold = wantsDisplayHold && !telemetry.lidClosed && !telemetry.displayAsleep
            && !systemSleeping && !sessionLocked && !system.isSessionLocked()
        if shouldHold, displaySleepAssertionID == 0 {
            displaySleepAssertionID = system.createIdleAssertion(true)
        } else if !shouldHold, displaySleepAssertionID != 0 {
            system.releaseIdleAssertion(displaySleepAssertionID)
            displaySleepAssertionID = 0
        }
    }

    func handleHardwareEvent() { refreshTelemetry() }

    /// In-app intent has a deadline; the persistent owner marker is only for cleanup after a crash.
    @discardableResult
    private func cutOffGuardIfNeeded() -> Bool {
        let expired = expirationDate.map { $0 <= Date() } == true
        let lowBattery = lowBatteryAutoRestore && !telemetry.isOnACPower && !telemetry.isCharging
            && (telemetry.batteryPercentage.map { $0 <= lowBatteryThreshold } == true)
        guard expired || lowBattery else { return false }
        if expirationDate != nil || wantsClamshellLock || isIdleKeepAwakeActive || isBlackoutActive {
            appendLog(expired
                ? ZtatL10n.tr("定时保活已到期，恢复默认休眠", "Keep-awake expired; restoring default sleep")
                : ZtatL10n.tr("电量已达到阈值，停止保活", "Battery cutoff reached; disabling guard"), isWarning: lowBattery)
            disableAll(allowPrompt: false)
        }
        return true
    }

    private func repairClamshellIfNeeded() {
        guard wantsClamshellLock, let session = verifiedClamshellSession, !attemptedRepair,
              !systemSleeping, clamshellWrite == nil, telemetry.observedSleepDisabled == false,
              !telemetry.lidClosed || telemetry.observedLidClosed == true else { return }
        // This early check avoids needless work. The effect still checks this same
        // session under the App/CLI commit lock, even if an intervening On set ownership again.
        guard system.isClamshellSessionCurrent(session), system.ownsSleepDisable() else {
            cancelClamshellIntent()
            return
        }
        attemptedRepair = true
        ZtatLog.powerGuard.notice("Requesting noninteractive clamshell repair after SleepDisabled=OFF")
        requestClamshellWrite(.init(change: .repair(session), allowPrompt: false))
    }

    private func verifyAfterHardwareChange() {
        // Catch settings applied shortly after an edge, even with the lid open.
        postHardwareCheck?.cancel()
        postHardwareCheck = nil
        guard !terminating, !systemSleeping, wantsClamshellLock, verifiedClamshellSession != nil else { return }
        postHardwareCheck = Task { [weak self] in
            for delay in [Duration.milliseconds(500), .milliseconds(1500)] {
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.refreshTelemetry()
            }
        }
    }

    private func updateClamshellWatch() {
        // The confirmed session outlives lid, AC and panel edges. IOKit may
        // not report a delayed SleepDisabled change even with the lid open.
        guard !terminating, !systemSleeping, wantsClamshellLock, verifiedClamshellSession != nil else {
            stopClamshellWatch()
            return
        }
        guard clamshellWatch == nil else { return }
        endClamshellWatchActivity = system.beginClamshellWatchActivity()
        clamshellWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.checkClamshellProtection()
            }
        }
    }

    private func stopClamshellWatch() {
        clamshellWatch?.cancel()
        clamshellWatch = nil
        endClamshellWatchActivity?()
        endClamshellWatchActivity = nil
    }

    private func checkClamshellProtection() {
        // Stable healthy samples are root-domain reads only; no display work, UI publication or sudo.
        let root = system.readClamshellState()
        let offAndNoWrite = root.sleepDisabled == false && clamshellWrite == nil
        let retired = offAndNoWrite && (verifiedClamshellSession.map { !system.isClamshellSessionCurrent($0) } == true
            || !system.ownsSleepDisable())
        if retired {
            // A stop must also retire a watch that has spent its repair budget.
            cancelClamshellIntent()
        }
        let canRecheckLoss = offAndNoWrite && !attemptedRepair && (!telemetry.lidClosed || root.lidClosed == true)
        guard retired || root.lidClosed != telemetry.observedLidClosed
            || root.sleepDisabled != telemetry.observedSleepDisabled || canRecheckLoss else { return }
        // Re-read through the normal path before recovery: apply power, deadline, ownership
        // and in-flight write rules, and use the same kernel-confirmed result as user actions.
        refreshTelemetry()
    }

    private func reconcileLidBrightness() {
        if didAutoDimForLid, !telemetry.lidClosed || !wantsClamshellLock {
            didAutoDimForLid = false
            _ = system.display.disableBlackout(retryOnFailure: true)
            appendLog(ZtatL10n.tr("检测到开盖，已自动恢复内建屏幕背光", "Lid opened; restored built-in backlight"))
        } else if autoDimOnLidClose, wantsClamshellLock, isClamshellLocked, telemetry.lidClosed,
                  !didAutoDimForLid, !isBlackoutActive, system.display.enableBlackout() {
            didAutoDimForLid = true
            appendLog(ZtatL10n.tr("检测到合盖，已自动关闭内建屏幕背光", "Lid closed; dimmed built-in backlight"))
        }
    }

    public func refreshTelemetry() { refreshTelemetry(displayAsleep: nil) }

    private func refreshTelemetry(displayAsleep: Bool? = nil, reconcileSession: Bool = true) {
        guard !terminating else { return }
        let previous = telemetry
        let sudoReady = ClamshellSudoEngine.shared.isPasswordlessSudoReadyCached()
        var next = system.snapshot(sudoReady)
        if let displayAsleep { next.displayAsleep = displayAsleep }
        next.isClamshellSudoLegacyOnly = ClamshellSudoEngine.shared.isClamshellSudoLegacyOnlyCached()
        next.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        next.isHighPowerMode = telemetry.isHighPowerMode
        next.supportsHighPowerMode = telemetry.supportsHighPowerMode
        next.retainLidIfUnknown(from: previous)
        telemetry = next
        isClamshellLocked = next.sleepDisabledKernel
        if next.observedSleepDisabled == false { needsManualSleepRecovery = false }
        // A write's own notification must not replenish the repair budget.
        if previous.lidClosed != next.lidClosed || previous.isOnACPower != next.isOnACPower {
            attemptedRepair = false
            verifyAfterHardwareChange()
        }
        if reconcileSession, cutOffGuardIfNeeded() { publishSnapshot(); return }

        reconcileLidBrightness()
        if isBlackoutActive && !next.lidClosed && !next.displayAsleep && system.display.reconcileExternalBrightnessChange() {
            isBlackoutActive = false
            removeBlackoutRecoveryHooks()
            appendLog(ZtatL10n.tr("检测到手动调亮屏幕，已自动退出熄屏状态", "Manual brightness increase detected; exited blackout"))
        }
        reconcileDisplayAssertion()
        if reconcileSession { repairClamshellIfNeeded() }
        updateClamshellWatch()
        publishSnapshot()
    }

    private func recoverFromUncleanExitIfNeeded() {
        if system.display.recoverFromCrashIfNeeded() {
            appendLog(ZtatL10n.tr("检测到上次异常退出处于熄屏状态，已自动恢复屏幕亮度", "Recovered built-in brightness after unclean exit"), isWarning: true)
        }
        if system.ownsSleepDisable() {
            requestClamshellWrite(.init(change: .disable, allowPrompt: false))
        }
    }

    func handleSystemWillSleep() {
        guard !terminating else { return }
        systemSleeping = true
        postHardwareCheck?.cancel()
        stopClamshellWatch()
        reconcileDisplayAssertion()
    }

    func handleSystemDidWake() {
        guard !terminating else { return }
        systemSleeping = false
        attemptedRepair = false
        refreshTelemetry()
        verifyAfterHardwareChange()
    }

    func handleScreensDidSleep() {
        refreshTelemetry(displayAsleep: true)
    }

    func handleSessionLockChanged(_ locked: Bool) {
        guard !terminating else { return }
        sessionLocked = locked
        refreshTelemetry()
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleScreensDidSleep()
                }
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshTelemetry(displayAsleep: false)
                }
            }
        )
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            sessionObservers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSessionLockChanged(locked)
                }
            })
        }
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemWillSleep() }
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemDidWake() }
            }
        )
        workspaceObservers.append(
            nc.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stopForTermination()
                }
            }
        )
        defaultCenterObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.refreshPowerModes()
                }
            }
        )
    }

    // MARK: - Unfocused Blackout Recovery (Local Esc + Carbon ⌘⌥B Hotkey, zero Accessibility permission needed)

    private func installBlackoutRecoveryHooks() {
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 { // Escape
                    Task { @MainActor [weak self] in
                        if self?.isBlackoutActive == true {
                            self?.toggleBlackoutMode()
                        }
                    }
                    return nil
                }
                return event
            }
        }

        if blackoutHotKeyRef == nil {
            if Self.hotKeyHandlerRef == nil {
                var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                var handlerRef: EventHandlerRef?
                let installStatus = InstallEventHandler(
                    GetApplicationEventTarget(),
                    { _, event, _ -> OSStatus in
                        var hkID = EventHotKeyID()
                        let err = GetEventParameter(
                            event,
                            EventParamName(kEventParamDirectObject),
                            EventParamType(typeEventHotKeyID),
                            nil,
                            MemoryLayout<EventHotKeyID>.size,
                            nil,
                            &hkID
                        )
                        guard err == noErr, hkID.signature == 0x5A545047, hkID.id == 1 else { // 'ZTPG'
                            return OSStatus(eventNotHandledErr)
                        }
                        Task { @MainActor in
                            if PowerGuardCoordinator.shared.isBlackoutActive {
                                PowerGuardCoordinator.shared.toggleBlackoutMode()
                            }
                        }
                        return noErr
                    },
                    1,
                    &eventType,
                    nil,
                    &handlerRef
                )
                if installStatus == noErr {
                    Self.hotKeyHandlerRef = handlerRef
                }
            }
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: 0x5A545047, id: 1)
            // ⌘⌥B works globally without Accessibility permission
            if RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(cmdKey | optionKey), hkID, GetApplicationEventTarget(), 0, &ref) == noErr {
                blackoutHotKeyRef = ref
            }
        }
    }

    private func removeBlackoutRecoveryHooks() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        if let ref = blackoutHotKeyRef {
            UnregisterEventHotKey(ref)
            blackoutHotKeyRef = nil
        }
        if let handler = Self.hotKeyHandlerRef {
            RemoveEventHandler(handler)
            Self.hotKeyHandlerRef = nil
        }
    }

    private func publishSnapshot() {
        if started, !terminating { ZtatPowerGuardRegistry.shared.publish(currentSnapshot) }
    }

    private func appendLog(_ message: String, isWarning: Bool = false) {
        logs.insert(PowerGuardLogEntry(message: message, isWarning: isWarning), at: 0)
        if logs.count > 60 {
            logs.removeLast(logs.count - 60)
        }
    }

    private func showToast(_ text: String) {
        toastDismissTask?.cancel()
        toastMessage = text
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.2))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}
