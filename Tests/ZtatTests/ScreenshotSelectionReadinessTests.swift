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
        var outcomes: [String] = []
        var stalePresentations = 0
        first.begin(readinessTimeout: .milliseconds(80), frozenFrames: { await stalled.get() },
                    presentFrames: { _ in stalePresentations += 1 }) {
            switch $0 {
            case .failed: outcomes.append("failed")
            case .cancelled: outcomes.append("cancelled")
            default: outcomes.append("unexpected")
            }
        }
        await stalled.waitUntilEntered()
        defer {
            stalled.resolve([1: frame])
            first.cancel()
        }
        #expect(ScreenshotSelectionController.isSessionOnScreen)
        try await Task.sleep(for: .milliseconds(240))
        #expect(outcomes == ["failed"])
        #expect(!ScreenshotSelectionController.isSessionOnScreen)

        // The shared service refuses a new start while this flag is set.
        // If old behavior still owns it, simulate no second entry, not a
        // concurrent begin that could overwrite its state.
        guard !ScreenshotSelectionController.isSessionOnScreen else { return }
        let retry = controller()
        var presentations = 0
        retry.begin(readinessTimeout: .milliseconds(80), frozenFrames: { [1: frame] },
                    presentFrames: { frames in
            if frames[1] === frame { presentations += 1 }
        }, completion: { _ in })
        defer { retry.cancel() }
        stalled.resolve([1: frame])
        try await Task.sleep(for: .milliseconds(240))
        #expect(presentations == 1)
        #expect(stalePresentations == 0)
        #expect(outcomes == ["failed"])
        #expect(ScreenshotSelectionController.isSessionOnScreen)
    }

    @Test("A cancelled preparation cannot publish an obsolete frame into a new chooser")
    func cancelledFramesDoNotPresent() async throws {
        let frame = try #require(testFrame())
        let pending = FrozenFrameGate()
        let first = controller()
        var cancellations = 0
        var presentations = 0
        first.begin(frozenFrames: { await pending.get() }, presentFrames: { _ in presentations += 1 }) {
            if case .cancelled = $0 { cancellations += 1 }
        }
        await pending.waitUntilEntered()
        first.cancel()
        pending.resolve([1: frame])
        try await Task.sleep(for: .milliseconds(60))
        #expect(cancellations == 1)
        #expect(presentations == 0)
        #expect(!ScreenshotSelectionController.isSessionOnScreen)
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
