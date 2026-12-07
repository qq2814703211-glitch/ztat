// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit

/// Starts a capture only once the panel that asked for it is really off
/// screen.
///
/// The three panels that offer a screenshot button — the status-bar hub, the
/// menu panel and the radial wheel — used to dismiss themselves and then wait
/// a hard-coded 0.14, 0.2 or 0.15 seconds before asking for the capture. Those
/// numbers were a guess at how long a close animation takes: too short and the
/// panel lands in its own screenshot, too long and the capture feels late.
///
/// AppKit closes an `NSPanel` synchronously and reports `isVisible` honestly,
/// so there is no need to guess. The gate asks the panel whether it is still
/// on screen and starts the capture the moment it is not. A deadline keeps a
/// panel that never closes from swallowing the capture entirely; when it
/// fires, the capture still runs — a late shot beats no shot.
@MainActor
enum CapturePanelGate {
    /// How long a closing panel may keep the capture waiting. This is a
    /// backstop for a panel that failed to close, not a delay: a panel that
    /// closes on the first check starts the capture on that same run loop
    /// turn.
    private static let closingDeadline: TimeInterval = 1.0

    /// How often a panel that is still closing is asked again. A panel close
    /// is synchronous, so in practice the first re-check already sees it gone;
    /// this only bounds how late a slower close is noticed.
    private static let recheckInterval: TimeInterval = 0.01

    /// Runs `capture` once every panel in `isStillOnScreen` reports `false`.
    ///
    /// - Parameters:
    ///   - isStillOnScreen: Asked on the main actor. Returning `true` means the
    ///     trigger panel is still visible and the capture has to wait.
    ///   - capture: The work to start, run on the main actor.
    static func run(whenOffScreen isStillOnScreen: @escaping () -> Bool,
                    capture: @escaping () -> Void) {
        let deadline = Date(timeIntervalSinceNow: closingDeadline)
        schedule(whenOffScreen: isStillOnScreen,
                 capture: capture,
                 deadline: deadline)
    }

    private static func schedule(whenOffScreen isStillOnScreen: @escaping () -> Bool,
                                 capture: @escaping () -> Void,
                                 deadline: Date) {
        guard isStillOnScreen() else {
            capture()
            return
        }
        guard Date() < deadline else {
            // The panel never reported itself gone. Capture anyway: a shot
            // that may include the panel is better than a button that did
            // nothing at all.
            capture()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckInterval) {
            schedule(whenOffScreen: isStillOnScreen,
                     capture: capture,
                     deadline: deadline)
        }
    }
}
