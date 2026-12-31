// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import VorssaintToolbox

/// Late close-confirmation callbacks: the route that asked for the close must
/// still be the live interactive one and the item must still be tracked as
/// closing; otherwise a delayed read may neither remove an entry nor advance
/// the pending commit (upstream vorssaint-utils #5109, missing from 1.1.5).
@Suite("Switcher late close confirmation")
struct SwitcherCloseConfirmationTests {
    private func outcome(
        sessionActive: Bool = true,
        routeIsInteractive: Bool = true,
        tapRecoveryPending: Bool = false,
        generationMatches: Bool = true,
        itemInSession: Bool = true,
        itemStillClosing: Bool = true,
        captureTimedOut: Bool = false,
        attempt: Int = 0,
        windowStillPresent: Bool = false
    ) -> SwitcherSupport.SwitcherCloseConfirmationOutcome {
        SwitcherSupport.closeConfirmationOutcome(
            sessionActive: sessionActive,
            routeIsInteractive: routeIsInteractive,
            tapRecoveryPending: tapRecoveryPending,
            generationMatches: generationMatches,
            itemInSession: itemInSession,
            itemStillClosing: itemStillClosing,
            captureTimedOut: captureTimedOut,
            attempt: attempt,
            windowStillPresent: windowStillPresent
        )
    }

    @Test func normalCloseRemovesEntry() {
        #expect(outcome() == .removeEntry)
    }

    @Test func lateCallbackAfterTapRecoveryOrSessionEndIsIgnored() {
        #expect(outcome(tapRecoveryPending: true) == .ignore)
        #expect(outcome(sessionActive: false) == .ignore)
        #expect(outcome(routeIsInteractive: false) == .ignore)
        #expect(outcome(generationMatches: false) == .ignore)
    }

    @Test func lateCallbackAfterCloseWasReleasedIsIgnored() {
        // The item was already restored to normal (closing tracking released),
        // or the close never marked it; a late read must not delete it.
        #expect(outcome(itemStillClosing: false) == .ignore)
        #expect(outcome(itemStillClosing: false, windowStillPresent: false) == .ignore)
    }

    @Test func itemGoneFromSessionStillReleasesClosingTracking() {
        #expect(outcome(itemInSession: false) == .keepEntry)
        #expect(outcome(itemInSession: false, captureTimedOut: true) == .keepEntry)
    }

    @Test func captureTimeoutKeepsBoundedTwoRetryBudgetThenRestoresEntry() {
        #expect(outcome(captureTimedOut: true, attempt: 0) == .retry)
        #expect(outcome(captureTimedOut: true, attempt: 1) == .retry)
        #expect(outcome(captureTimedOut: true, attempt: 2) == .keepEntry)
        #expect(outcome(captureTimedOut: true, attempt: 3) == .keepEntry)
    }

    @Test func windowStillPresentRetriesThenRestoresEntry() {
        #expect(outcome(attempt: 0, windowStillPresent: true) == .retry)
        #expect(outcome(attempt: 1, windowStillPresent: true) == .retry)
        #expect(outcome(attempt: 2, windowStillPresent: true) == .keepEntry)
    }

    @Test func timeoutWinsOverPresentWindowVerdict() {
        // A timed-out read is not evidence either way; it spends the timeout
        // branch and keeps the entry when the budget is spent.
        #expect(outcome(captureTimedOut: true, attempt: 2, windowStillPresent: true) == .keepEntry)
    }
}
