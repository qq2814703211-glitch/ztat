// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import StatsKit

@Suite("Stats upstream integration")
struct StatsSyncTests {
    @MainActor @Test func variablesWithCommonPrefix() {
        let values = TextWidget.parseText("$up $upload $up.speed")
        #expect(values.map { $0.key } == ["$up", "$upload", "$up"])
        #expect(values.first?.value == "speed")
    }

    @Test func popupRegistrationRejectsTypingAndDuplicateModifiers() {
        #expect(PopupHotKey([1]) == nil)
        #expect(PopupHotKey([60, 1]) == nil)
        #expect(PopupHotKey([55, 55, 1]) == nil)
        #expect(PopupHotKey([59, 55, 1]) == PopupHotKey([55, 59, 1]))
        #expect(PopupHotKey([59, 55, 1])?.keyCode == 1)
        #expect(PopupHotKey([122]) != nil)
    }

    @Test func previewKeysAndWidgetTypes() {
        #expect(DB.historyPath("a~/b") == "a~0~1b")
        #expect(widget_t.date != widget_t.stack)
    }

    @Test func processReaderDrainsAndDecodes() {
        let large = processList(path: "/usr/bin/printf", arguments: ["%090000d", "1"], timeout: 3)
        #expect(large?.count == 90000)
        #expect(process(path: "/bin/sleep", arguments: ["2"], timeout: 0.02) == nil)
        #expect(processList(path: "/usr/bin/printf", arguments: ["a\\377b"]) == "a�b")
        #expect(process(path: "/usr/bin/printf", arguments: ["a\\377b"]) == nil)
    }
}
