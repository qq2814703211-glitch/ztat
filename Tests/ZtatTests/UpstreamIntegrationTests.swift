// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import Network
import Testing
@testable import StatusTrioCore
@testable import VorssaintToolbox
@testable import ZtatIsland

@Suite("Embedded upstream behavior")
struct UpstreamIntegrationTests {
    @Test func physicalLinkInferenceOnlyForTunnels() {
        func snapshot(_ name: String, explicitWiFi: Bool = false) -> NetworkPathSnapshot {
            NetworkPathSnapshot.resolve(connected: true, usesWired: false, usesWireless: explicitWiFi,
                                        usesOther: true, availableInterfaces: [
                                            .init(name: name, type: .other),
                                            .init(name: "en8", type: .wiredEthernet),
                                            .init(name: "en0", type: .wifi)
                                        ], constrained: true)
        }
        #expect(snapshot("utun4").wired)
        #expect(!snapshot("utun4").wireless)
        #expect(snapshot("utun4").constrained)
        #expect(!snapshot("bridge0").wired)
        #expect(!snapshot("utun4", explicitWiFi: true).wired)
    }

    @MainActor @Test func singleHostActions() {
        let sections = ZtatStatusTrioHost.shared.settingsSectionItems().map(\.id)
        #expect(Set(["collection", "colors", "quickActions"]).isSubset(of: Set(sections)))
        #expect(!sections.contains("menuBarInstances"))
        #expect(Set(QuickActionID.defaultEnabledOrder).isDisjoint(with: QuickActionID.optionalOrder))
        #expect(QuickActionConfiguration.sanitized(["nightShift", "unknown", "nightShift"]) == [.nightShift])
    }

    @Test func clipboardOwnership() {
        #expect(ScreenshotSupport.shouldRunBackgroundAutoCopy(autoCopyEnabled: true, defaultAction: .none))
        #expect(!ScreenshotSupport.shouldRunBackgroundAutoCopy(autoCopyEnabled: true, defaultAction: .copy))
        #expect(!ScreenshotSupport.shouldRunBackgroundAutoCopy(autoCopyEnabled: true, defaultAction: .saveAndCopy, saved: true))
        #expect(ScreenshotSupport.shouldRunBackgroundAutoCopy(autoCopyEnabled: true, defaultAction: .saveAndCopy))
    }

    @Test func recorderAvoidsLateStartsAndUnboundedQuit() {
        #expect(!RecorderSupport.pendingStartIsAuthorized(requestGeneration: 1, currentGeneration: 2, featureIsAvailable: true))
        #expect(!RecorderSupport.pendingStartIsAuthorized(requestGeneration: 2, currentGeneration: 2, featureIsAvailable: false))
        var deadline: SuspendingClock.Instant?
        let start = SuspendingClock.now
        let blocked = RecorderSupport.shouldCancelVideoQuit(isFinishing: true, isAudioOnly: false, deadline: &deadline, now: start)
        let retry = RecorderSupport.shouldCancelVideoQuit(isFinishing: true, isAudioOnly: false, deadline: &deadline, now: start + .seconds(21))
        #expect(blocked)
        #expect(!retry)
    }

    @Test func displayAndTabFallback() {
        #expect(NotchHostDisplay.resolve(preferred: nil, main: 3, builtIn: 1, first: 2, automaticallySwitch: false) == 1)
        #expect(NotchHostDisplay.resolve(preferred: 2, main: 3, builtIn: 1, first: 2, automaticallySwitch: true) == 2)
        #expect(NotchOpenDestination.timer.resolved(available: [.notes, .home]) == .home)
        #expect(NotchOpenDestination.lastUsed.resolved(available: [.home]) == nil)
    }

    @Test func backupExcludesSensitiveAndHostOwnedState() throws {
        let payload: [String: Any] = ["format": SettingsPorter.formatIdentifier, "version": SettingsPorter.currentVersion,
                                      "settings": ["showCalendar": true, "openaiApiKey": "", "enableDynamicIsland": false,
                                                   "savedNotes": [], "enableThirdPartyExtensions": true]]
        let settings = try SettingsPorter.validate(JSONSerialization.data(withJSONObject: payload))
        #expect(Set(settings.keys) == ["showCalendar"])
    }
}
