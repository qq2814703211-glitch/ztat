// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Combine
import Defaults
import Foundation
import os
import Testing
@testable import ZtatIsland

@MainActor
@Suite("Atoll hosted observers")
struct AtollHostRegressionTests {
    @Test(arguments: ["com.netease.163music", "com.tencent.QQMusicMac", "com.apple.Music"])
    func musicLaunchAndExitFollowTheWaveformSetting(_ bundleID: String) {
        let center = NotificationCenter()
        let state = OSAllocatedUnfairLock(initialState: WaveformState())
        let observation = ZtatIslandController.observeAudioTapChanges(
            in: center, routeCenter: NotificationCenter(),
            isWaveformEnabled: { state.withLock { $0.enabled } },
            restartCapture: { state.withLock { $0.restarts += 1 } },
            scheduleAfterLaunch: { restart in state.withLock { $0.pendingLaunches.append(restart) } }
        )
        defer { observation.cancel() }

        func post(_ name: Notification.Name, application: MusicApplication) {
            center.post(name: name, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: application])
        }
        func finishLaunches() {
            let pending = state.withLock { state in
                defer { state.pendingLaunches.removeAll() }
                return state.pendingLaunches
            }
            pending.forEach { $0() }
        }
        let launch = NSWorkspace.didLaunchApplicationNotification
        let terminate = NSWorkspace.didTerminateApplicationNotification
        let music = MusicApplication(bundleID)
        post(launch, application: music)
        post(terminate, application: music)
        #expect(state.withLock { !$0.enabled && $0.pendingLaunches.isEmpty && $0.restarts == 0 })

        state.withLock { $0.enabled = true }
        let unrelated = MusicApplication("dev.ztat.test.unrelated")
        post(launch, application: unrelated)
        post(terminate, application: unrelated)
        center.post(name: launch, object: nil) // No NSRunningApplication in the payload.
        #expect(state.withLock { $0.pendingLaunches.isEmpty && $0.restarts == 0 })

        post(terminate, application: music)
        #expect(state.withLock { $0.restarts == 1 })
        post(launch, application: music)
        #expect(state.withLock { $0.pendingLaunches.count == 1 && $0.restarts == 1 })
        finishLaunches()
        #expect(state.withLock { $0.restarts == 2 })

        post(launch, application: music)
        #expect(state.withLock { $0.pendingLaunches.count == 1 })
        state.withLock { $0.enabled = false }
        finishLaunches()
        #expect(state.withLock { $0.restarts == 2 })
    }

    @Test(arguments: ["com.netease.163music", "com.tencent.QQMusicMac", "com.apple.Music"])
    func pausingDiscardsOldPlayerLaunchesEvenAcrossResume(_ bundleID: String) throws {
        let workspace = NotificationCenter()
        let routeCenter = NotificationCenter()
        let state = OSAllocatedUnfairLock(initialState: WaveformState(enabled: true))
        func observe() -> AnyCancellable {
            ZtatIslandController.observeAudioTapChanges(
                in: workspace, routeCenter: routeCenter,
                isWaveformEnabled: { state.withLock { $0.enabled } },
                restartCapture: { state.withLock { $0.restarts += 1 } },
                scheduleAfterLaunch: { restart in state.withLock { $0.pendingLaunches.append(restart) } }
            )
        }
        let application = MusicApplication(bundleID)
        func post(_ name: Notification.Name) {
            workspace.post(name: name, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: application])
        }
        func takeLaunch() throws -> @Sendable () -> Void {
            try #require(state.withLock { state in
                state.pendingLaunches.isEmpty ? nil : state.pendingLaunches.removeFirst()
            })
        }
        let launch = NSWorkspace.didLaunchApplicationNotification
        let terminate = NSWorkspace.didTerminateApplicationNotification

        let old = observe()
        post(launch)
        let whilePaused = try takeLaunch()
        post(launch)
        let afterResume = try takeLaunch()
        old.cancel()

        post(launch)
        post(terminate)
        routeCenter.post(name: .systemAudioRouteDidChange, object: nil)
        #expect(state.withLock { $0.enabled && $0.pendingLaunches.isEmpty && $0.restarts == 0 })
        whilePaused()
        let whilePausedRestarts = state.withLock { $0.restarts }
        #expect(whilePausedRestarts == 0)

        let current = observe()
        defer { current.cancel() }
        afterResume()
        let afterResumeRestarts = state.withLock { $0.restarts }
        #expect(afterResumeRestarts == whilePausedRestarts)
        post(launch)
        let newLaunch = try takeLaunch()
        newLaunch()
        post(terminate)
        routeCenter.post(name: .systemAudioRouteDidChange, object: nil)
        #expect(state.withLock { $0.enabled && $0.restarts == afterResumeRestarts + 3 })
    }

    @Test func timerSettingsResizeInPlaceUsingCommittedValues() async throws {
        let fixture = try TimerHeightFixture()
        defer { fixture.reset() }
        let observation = fixture.observe()
        defer { observation.cancel() }
        await nextMainQueueTurn()
        fixture.appliedHeights.removeAll()
        let base = fixture.height

        Defaults[fixture.showsPresets] = true
        await nextMainQueueTurn()
        let withPresets = fixture.height
        #expect(withPresets > base)
        #expect(fixture.appliedHeights == [withPresets])

        Defaults[fixture.presets].append(TimerPreset.defaultPresets[0])
        await nextMainQueueTurn()
        let withExtraPreset = fixture.height
        #expect(withExtraPreset > withPresets)
        #expect(fixture.appliedHeights == [withPresets, withExtraPreset])

        Defaults[fixture.showsPresets] = false
        await nextMainQueueTurn()
        #expect(fixture.appliedHeights == [withPresets, withExtraPreset, base])

        Defaults[fixture.inputStyle] = .ruler
        await nextMainQueueTurn()
        let withRuler = fixture.height
        #expect(withRuler > base)
        #expect(fixture.appliedHeights == [withPresets, withExtraPreset, base, withRuler])

        fixture.isTimerActive = true
        await nextMainQueueTurn()
        #expect(fixture.height == base)
        #expect(fixture.appliedHeights == [withPresets, withExtraPreset, base, withRuler, base])
        #expect(fixture.currentView == .timer)
    }

    @Test func timerSettingsDoNotResizeAnotherTabAndCancelWithTheHost() async throws {
        let fixture = try TimerHeightFixture()
        defer { fixture.reset() }
        fixture.currentView = .home
        let observation = fixture.observe()

        Defaults[fixture.showsPresets] = true
        Defaults[fixture.presets].append(TimerPreset.defaultPresets[0])
        Defaults[fixture.inputStyle] = .ruler
        fixture.isTimerActive = true
        await nextMainQueueTurn()
        #expect(fixture.appliedHeights.isEmpty)

        fixture.currentView = .timer
        fixture.isTimerActive = false
        await nextMainQueueTurn()
        #expect(fixture.appliedHeights == [fixture.height])

        observation.cancel()
        Defaults[fixture.showsPresets] = false
        await nextMainQueueTurn()
        #expect(fixture.appliedHeights.count == 1)
    }

    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

private final class MusicApplication: NSRunningApplication, @unchecked Sendable {
    private let identifier: String

    init(_ identifier: String) {
        self.identifier = identifier
        super.init()
    }

    override var bundleIdentifier: String? { identifier }
}

private struct WaveformState {
    var enabled = false
    var restarts = 0
    var pendingLaunches: [@Sendable () -> Void] = []
}

@MainActor
private final class TimerHeightFixture {
    private let suiteName = "dev.ztat.test.timer-height.\(UUID())"
    private let suite: UserDefaults
    let showsPresets: Defaults.Key<Bool>
    let presets: Defaults.Key<[TimerPreset]>
    let inputStyle: Defaults.Key<TimerInputStyle>
    @Published var isTimerActive = false
    var currentView: NotchViews = .timer
    var appliedHeights: [CGFloat] = []

    init() throws {
        let suite = try #require(UserDefaults(suiteName: suiteName))
        self.suite = suite
        showsPresets = .init(Defaults.Keys.showTimerPresetsInNotchTab.name, default: false, suite: suite)
        presets = .init(Defaults.Keys.timerPresets.name, default: TimerPreset.defaultPresets, suite: suite)
        inputStyle = .init(Defaults.Keys.timerInputStyle.name, default: .manual, suite: suite)
        Defaults[showsPresets] = false
        Defaults[presets] = Array(TimerPreset.defaultPresets.prefix(3))
        Defaults[inputStyle] = .manual
    }

    var height: CGFloat {
        TimerTabLayout.tabHeight(
            baseHeight: 190, closedNotchHeight: 32, isTimerActive: isTimerActive,
            showsPresets: Defaults[showsPresets], presetCount: Defaults[presets].count,
            usesRuler: Defaults[inputStyle] == .ruler
        )
    }

    func observe() -> AnyCancellable {
        ZtatIslandController.observeTimerTabHeightInputs(
            $isTimerActive, preferencesSuite: suite,
            currentView: { self.currentView }, resize: { self.appliedHeights.append(self.height) }
        )
    }

    func reset() {
        suite.removePersistentDomain(forName: suiteName)
    }
}
