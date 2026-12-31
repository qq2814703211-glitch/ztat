// SPDX-License-Identifier: GPL-3.0-or-later

import Dispatch
import Testing
import ZtatCore
@testable import ZtatApp

@MainActor
@Suite("Settings sidebar selection")
struct SettingsSidebarSelectionTests {
    @Test("The List binding cannot publish to SwiftUI during its own writeback")
    func listWriteback() async {
        let state = ZtatSettingsWindowState()
        var publishes = 0
        let subscription = state.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }
        let selection = state.sidebarSelection

        selection.wrappedValue = .taskManager
        selection.wrappedValue = .taskManager
        #expect(publishes == 0)
        #expect(state.selection == .general)

        await mainQueueTurn()
        #expect(state.selection == .taskManager)
        #expect(selection.wrappedValue == .taskManager)
        #expect(publishes == 1)
    }

    @Test("Latest sidebar choice wins, but direct navigation invalidates earlier sidebar writes")
    func latestRouteWins() async {
        let state = ZtatSettingsWindowState()
        let selection = state.sidebarSelection
        var publishes = 0
        let subscription = state.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }

        selection.wrappedValue = .permissions
        selection.wrappedValue = .taskManager
        await mainQueueTurn()
        #expect(state.selection == .taskManager)
        #expect(publishes == 1)

        selection.wrappedValue = .powerGuard
        state.apply(route: .general)
        #expect(state.selection == .general)
        await mainQueueTurn()
        #expect(state.selection == .general)
        #expect(publishes == 2)
    }

    @Test("Close or minimize retires queued sidebar selections without changing the active page")
    func hiddenWindow() async {
        let state = ZtatSettingsWindowState()
        let selection = state.sidebarSelection
        selection.wrappedValue = .permissions
        state.isWindowVisible = false
        selection.wrappedValue = .powerGuard
        state.isWindowVisible = true
        await mainQueueTurn()
        #expect(state.selection == .general)

        selection.wrappedValue = .taskManager
        await mainQueueTurn()
        #expect(state.selection == .taskManager)
    }

    private func mainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
