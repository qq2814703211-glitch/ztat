// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import StatusTrioCore

@Suite("Status Trio 1.1.6 regressions")
struct StatusTrioRegressionTests {
    private func version(_ major: Int, _ minor: Int = 0) -> OperatingSystemVersion {
        OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
    }

    /// 2602 ②: the native Charging group belongs to macOS 26+ only; 14/15
    /// must not show it and the legacy SMC group stays disabled in ztat.
    @Test func nativeChargingGroupOnlyOnMacOS26AndLater() {
        #expect(!ChargeLimitSystemVersionGate.showsNativeChargingGroup(version: version(14)))
        #expect(!ChargeLimitSystemVersionGate.showsNativeChargingGroup(version: version(15, 7)))
        #expect(!ChargeLimitSystemVersionGate.showsNativeChargingGroup(version: version(25)))
        #expect(ChargeLimitSystemVersionGate.showsNativeChargingGroup(version: version(26)))
        #expect(ChargeLimitSystemVersionGate.showsNativeChargingGroup(version: version(26, 3)))
        #expect(ChargeLimitSystemVersionGate.showsNativeChargingGroup(version: version(27)))
    }

    /// 2602 ①: the guide only offers panel sections. Ticking every row the
    /// guide can render must never write an enabled menu-bar preset, because
    /// the embedded host has no MenuBarInstancesRuntime consumer.
    @MainActor @Test func guideOnlyTogglesPanelSectionsAndLeavesMenuBarInstancesUntouched() {
        let suite = "dev.ztat.tests.guide.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        let menuBarBefore = store.menuBarInstances

        let sections = IconGuideSetupActions.orderedPanelSections(settings: store)
        #expect(!sections.isEmpty)
        #expect(sections == store.popupSectionOrder)

        for section in sections {
            let wasEnabled = store.enabledPopupSections.contains(section)
            _ = IconGuideSetupActions.setPopupSection(section, enabled: !wasEnabled, settings: store)
            #expect(store.enabledPopupSections.contains(section) == !wasEnabled)
            _ = IconGuideSetupActions.setPopupSection(section, enabled: wasEnabled, settings: store)
            #expect(store.enabledPopupSections.contains(section) == wasEnabled)
        }

        #expect(store.menuBarInstances == menuBarBefore)
        #expect(!store.menuBarInstances.instances.contains(where: { $0.isEnabled }))
    }

    /// 2602 ③: the lookup key matches the enum and all 12 tables, and the
    /// visible wording still names ztat.
    @MainActor @Test func findStatusTrioStepResolvesWithZtatInEveryLanguage() {
        let key = LocalizationKey.guideMenuBarHelpFindStatusTrioStep
        #expect(key.rawValue == "guide.menuBarHelp.findStatusTrioStep")
        for language in AppLanguage.allCases {
            let value = Localization.shared.string(key, language: language)
            #expect(value != key.rawValue, "missing translation for \(language.rawValue)")
            #expect(value.contains("ztat"), "expected ztat in \(language.rawValue): \(value)")
        }
    }

    /// Wiring guards for the two view-level fixes: the guide offers no
    /// menu-bar preset affordance and the battery section gates the native
    /// charging group behind the macOS 26+ gate (legacy SMC stays unused).
    @Test func viewWiringKeepsGuidePanelOnlyAndGatesNativeCharging() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Packages/ZtatStatusTrio/Sources/StatusTrioCore")
        let guide = try String(contentsOf: root.appendingPathComponent("UI/IconGuideSetupView.swift"), encoding: .utf8)
        #expect(!guide.contains("setMenuBarPreset"))
        #expect(!guide.contains("orderedMenuBarPresets"))
        #expect(!guide.contains("guideSetupMenuBarTitle"))
        #expect(guide.contains("orderedPanelSections"))

        let battery = try String(contentsOf: root.appendingPathComponent("UI/Settings/BatterySectionView.swift"), encoding: .utf8)
        #expect(battery.contains("if ChargeLimitSystemVersionGate.showsNativeChargingGroup() {"))
        let env = try String(contentsOf: root.appendingPathComponent("App/AppEnvironment.swift"), encoding: .utf8)
        #expect(env.contains("let legacyChargeLimit: LegacyChargeLimitController? = nil"))
    }

    /// Every LocalizationKey case has a row in each of the 12 tables and no
    /// table keeps the historic misspelled key or the removed menu-bar guide
    /// copy.
    @Test func localizationTablesMatchEnumKeys() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Packages/ZtatStatusTrio/Sources/StatusTrioCore/Resources")
        let keys = Set(LocalizationKey.allCases.map(\.rawValue))
        #expect(!keys.contains("guide.setup.menuBar.title"))
        #expect(!keys.contains("guide.setup.menuBar.description"))
        #expect(keys.contains("guide.menuBarHelp.findStatusTrioStep"))

        for language in AppLanguage.allCases {
            let file = root.appendingPathComponent("\(language.rawValue).lproj/Localizable.strings")
            let text = try String(contentsOf: file, encoding: .utf8)
            var table: [String] = []
            for line in text.split(separator: "\n") {
                guard line.hasPrefix("\""), let end = line.dropFirst().firstIndex(of: "\"") else { continue }
                table.append(String(line[line.index(after: line.startIndex)..<end]))
            }
            #expect(Set(table) == keys, "table mismatch for \(language.rawValue)")
            #expect(table.count == keys.count, "duplicate rows in \(language.rawValue)")
            #expect(!table.contains("guide.menuBarHelp.findztatStep"))
        }
    }
}
