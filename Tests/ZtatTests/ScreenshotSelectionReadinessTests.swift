// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Testing
@preconcurrency @testable import VorssaintToolbox

@MainActor
@Suite("Shared screenshot selection readiness", .serialized)
struct ScreenshotSelectionReadinessTests {
    @Test("No frozen frame retires the shared chooser; a retry opens and late old frames cannot present")
    func stalledFramesDoNotOwnNextSelection() async throws {
        let frame = try #require(testFrame())
        let stalled = FrozenFrameGate()
        let first = controller()
        let clock = ReadinessClockProbe()
        let timeout = Duration.milliseconds(80)
        let deadline = clock.now + timeout
        var outcomes: [String] = []
        var stalePresentations = 0
        let work = try #require(first.begin(readinessTimeout: timeout, readinessClock: clock.clock,
                                           frozenFrames: { await stalled.get() },
                                           presentFrames: { _ in stalePresentations += 1 }) {
            switch $0 {
            case .failed: outcomes.append("failed")
            case .cancelled: outcomes.append("cancelled")
            default: outcomes.append("unexpected")
            }
        })
        defer {
            stalled.resolve([1: frame])
            first.cancel()
        }
        #expect(ScreenshotSelectionController.isSessionOnScreen)
        await stalled.waitUntilEntered()
        #expect(ScreenshotSelectionController.isSessionOnScreen)
        #expect(outcomes.isEmpty)
        clock.advance(to: deadline)
        await work.deadline.value
        #expect(clock.deadlines == [deadline])
        #expect(outcomes == ["failed"])
        #expect(!ScreenshotSelectionController.isSessionOnScreen)

        // The shared service refuses a new start while this flag is set.
        // If old behavior still owns it, simulate no second entry, not a
        // concurrent begin that could overwrite its state.
        guard !ScreenshotSelectionController.isSessionOnScreen else { return }
        let retry = controller()
        let retryClock = ReadinessClockProbe()
        let retryDeadline = retryClock.now + timeout
        var presentations = 0
        var retryCompletions = 0
        let retryWork = try #require(retry.begin(readinessTimeout: timeout, readinessClock: retryClock.clock,
                                                frozenFrames: { [1: frame] }, presentFrames: { frames in
            if frames[1] === frame { presentations += 1 }
        }, completion: { _ in retryCompletions += 1 }))
        defer { retry.cancel() }
        await retryWork.preparation.value
        #expect(presentations == 1)
        stalled.resolve([1: frame])
        await work.preparation.value
        retryClock.advance(to: retryDeadline)
        await retryWork.deadline.value
        #expect(presentations == 1)
        #expect(stalePresentations == 0)
        #expect(outcomes == ["failed"])
        #expect(retryCompletions == 0)
        #expect(ScreenshotSelectionController.isSessionOnScreen)
    }

    @Test("A cancelled preparation cannot publish an obsolete frame into a new chooser")
    func cancelledFramesDoNotPresent() async throws {
        let frame = try #require(testFrame())
        let pending = FrozenFrameGate()
        let first = controller()
        let clock = ReadinessClockProbe()
        var cancellations = 0
        var presentations = 0
        let work = try #require(first.begin(readinessClock: clock.clock, frozenFrames: { await pending.get() },
                                           presentFrames: { _ in presentations += 1 }) {
            if case .cancelled = $0 { cancellations += 1 }
        })
        defer {
            pending.resolve([1: frame])
            first.cancel()
        }
        await pending.waitUntilEntered()
        first.cancel()
        #expect(cancellations == 1)
        #expect(!ScreenshotSelectionController.isSessionOnScreen)
        guard !ScreenshotSelectionController.isSessionOnScreen else { return }

        let next = controller()
        let nextClock = ReadinessClockProbe()
        var nextPresentations = 0
        let nextWork = try #require(next.begin(readinessClock: nextClock.clock, frozenFrames: { [1: frame] },
                                              presentFrames: { _ in nextPresentations += 1 }, completion: { _ in }))
        defer { next.cancel() }
        await nextWork.preparation.value
        pending.resolve([1: frame])
        await work.preparation.value
        await work.deadline.value
        #expect(cancellations == 1)
        #expect(presentations == 0)
        #expect(nextPresentations == 1)
        #expect(ScreenshotSelectionController.isSessionOnScreen)
    }

    @Test("The production clock expires a chooser with no frozen frame")
    func continuousClockRetiresAStalledSelection() async throws {
        let pending = FrozenFrameGate()
        let chooser = controller()
        let timeout = Duration.milliseconds(80)
        let started = ContinuousClock.now
        var failures = 0
        let work = try #require(chooser.begin(readinessTimeout: timeout, frozenFrames: { await pending.get() },
                                             presentFrames: { _ in Issue.record("No frames were released") }) {
            if case .failed = $0 { failures += 1 }
        })
        defer {
            pending.resolve([:])
            chooser.cancel()
        }
        // Check ownership in the same actor turn. Afterwards join the actual
        // timer task, without assuming when the test or frame request resumes.
        #expect(ScreenshotSelectionController.isSessionOnScreen)
        await work.deadline.value
        #expect(ContinuousClock.now >= started + timeout)
        #expect(failures == 1)
        #expect(!ScreenshotSelectionController.isSessionOnScreen)
        pending.resolve([:])
        await work.preparation.value
    }

    private func controller() -> ScreenshotSelectionController {
        ScreenshotSelectionController(freeze: true, includePointer: false, showLastRegion: false)
    }

    private func testFrame() -> CGImage? {
        CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
    }
}

@MainActor
private final class ReadinessClockProbe {
    private(set) var now = ContinuousClock.now
    private(set) var deadlines: [ContinuousClock.Instant] = []
    // A probe belongs to one chooser; it never coordinates other test suites.
    private var sleeper: (deadline: ContinuousClock.Instant, continuation: CheckedContinuation<Void, Never>)?

    var clock: ScreenshotSelectionController.ReadinessClock {
        .init(now: { self.now }, sleepUntil: { try await self.sleep(until: $0) })
    }

    func advance(to instant: ContinuousClock.Instant) {
        precondition(instant >= now)
        now = instant
        if let sleeper, sleeper.deadline <= now { resumeSleeper() }
    }

    private func sleep(until deadline: ContinuousClock.Instant) async throws {
        deadlines.append(deadline)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if now >= deadline || Task.isCancelled { continuation.resume() }
                else {
                    precondition(sleeper == nil)
                    sleeper = (deadline, continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in self.resumeSleeper() }
        }
        try Task.checkCancellation()
    }

    private func resumeSleeper() {
        let current = sleeper
        sleeper = nil
        current?.continuation.resume()
    }
}

@MainActor
private final class FrozenFrameGate {
    private var frames: CheckedContinuation<[CGDirectDisplayID: CGImage], Never>?
    private var entered: CheckedContinuation<Void, Never>?

    func get() async -> [CGDirectDisplayID: CGImage] {
        await withCheckedContinuation { continuation in
            frames = continuation
            entered?.resume()
            entered = nil
        }
    }

    func waitUntilEntered() async {
        guard frames == nil else { return }
        await withCheckedContinuation { entered = $0 }
    }

    func resolve(_ value: [CGDirectDisplayID: CGImage]) {
        frames?.resume(returning: value)
        frames = nil
    }
}
