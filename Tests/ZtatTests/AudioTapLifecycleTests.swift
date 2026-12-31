// SPDX-License-Identifier: GPL-3.0-or-later
import Dispatch
import Foundation
import Testing
import os
@testable import ZtatIsland

@MainActor
@Suite("AudioTap capture lifecycle")
struct AudioTapLifecycleTests {
    @Test func stoppingDuringDebounceCannotAffectTheNextSession() throws {
        let fixture = AudioTapFixture()
        defer { fixture.tap.stopCapture() }
        fixture.tap.startCapture()
        fixture.drainAudioQueue()
        fixture.tap.restartCapture()
        let oldRestart = try #require(fixture.takeRestart())

        fixture.tap.stopCapture()
        fixture.tap.startCapture()
        fixture.drainAudioQueue()
        fixture.resetEvents()
        oldRestart.perform()
        fixture.drainAudioQueue()
        #expect(fixture.events.isEmpty)

        fixture.tap.restartCapture()
        try #require(fixture.takeRestart()).perform()
        fixture.drainAudioQueue()
        #expect(fixture.events == [.stop, .start])
    }

    @Test func stoppingAfterDebounceHandsOffDiscardsTheQueuedRestart() throws {
        let fixture = AudioTapFixture()
        defer { fixture.tap.stopCapture() }
        fixture.tap.startCapture()
        fixture.drainAudioQueue()
        fixture.resetEvents()

        fixture.tap.restartCapture()
        try #require(fixture.takeRestart()).perform()
        #expect(fixture.enqueuedCount == 1) // Already handed off to the audio queue.
        // The fixture holds the handed-off block until stopCapture's synchronous queue drain.
        fixture.tap.stopCapture()
        let stoppedEvents = fixture.events
        #expect(stoppedEvents == [.stop])

        fixture.tap.startCapture()
        fixture.drainAudioQueue()
        #expect(fixture.events == stoppedEvents + [.start])
    }

    @Test func restartWhileStoppedDoesNotEvenScheduleWithWaveformPreferenceOn() {
        let fixture = AudioTapFixture()
        fixture.tap.startCapture()
        fixture.drainAudioQueue()
        fixture.tap.stopCapture()
        fixture.tap.restartCapture()
        #expect(fixture.takeRestart() == nil)
    }
}

@MainActor
private final class AudioTapFixture {
    enum Event: Equatable, Sendable { case start, stop }

    // Stored under the lock and performed only by the main-actor fixture.
    private struct ScheduledRestart: @unchecked Sendable {
        let item: DispatchWorkItem
    }

    private struct State: Sendable {
        var events: [Event] = []
        var pending: [ScheduledRestart] = []
    }
    private let queue = AudioQueueFixture()
    private let state = OSAllocatedUnfairLock(initialState: State())
    lazy var tap: AudioTap = {
        let state = self.state
        return AudioTap(
            enqueueAudio: queue.enqueue,
            syncAudio: queue.sync,
            isWaveformEnabled: { true },
            scheduleRestart: { _, item in
                let restart = ScheduledRestart(item: item)
                state.withLock { $0.pending.append(restart) }
            },
            captureEffects: .init(
                start: { state.withLock { $0.events.append(.start) } },
                stop: { state.withLock { $0.events.append(.stop) } }
            )
        )
    }()

    var events: [Event] { state.withLock { $0.events } }
    var enqueuedCount: Int { queue.enqueuedCount }
    func resetEvents() { state.withLock { $0.events.removeAll() } }
    func drainAudioQueue() { queue.drain() }
    func takeRestart() -> DispatchWorkItem? {
        state.withLock { $0.pending.isEmpty ? nil : $0.pending.removeFirst() }?.item
    }
}

private final class AudioQueueFixture: Sendable {
    private let queue = DispatchQueue(label: "dev.ztat.test.audiotap")
    private let pending = OSAllocatedUnfairLock(initialState: [@Sendable () -> Void]())

    func enqueue(_ work: @escaping @Sendable () -> Void) {
        pending.withLock { $0.append(work) }
    }

    var enqueuedCount: Int { pending.withLock { $0.count } }

    func drain() {
        let work = pending.withLock { pending in
            defer { pending.removeAll() }
            return pending
        }
        queue.sync { work.forEach { $0() } }
    }

    func sync(_ work: @escaping @Sendable () -> Void) {
        drain()
        queue.sync(execute: work)
    }
}
