/*
 * Atoll (DynamicIsland)
 * Copyright (C) 2024-2026 Atoll Contributors
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import Foundation

extension Notification.Name {
    static let keyboardBacklightDidChange = Notification.Name("DynamicIsland.keyboardBacklightDidChange")
}

final class SystemKeyboardBacklightController {
    static let shared = SystemKeyboardBacklightController()

    var onBacklightChange: ((Float) -> Void)?

    private let workerQueue = DispatchQueue(label: "dev.ztat.island.keyboardBacklight", qos: .userInitiated)
    private let notificationCenter = NotificationCenter.default
    private var isRunning = false

    /// Last level this controller read or set.
    ///
    /// Reading the real level shells out to `corebrightnessdiag status-info`
    /// and blocks until the child exits, which is why every read below already
    /// runs on `workerQueue`. `currentLevel` is called from the media-key path
    /// on the main thread, so it returns this cached value instead of shelling
    /// out there. Updated on every read and every set, so it stays in step with
    /// what the hardware was last told.
    private var lastKnownLevel: Float = 0
    /// Whether `lastKnownLevel` came from the hardware yet. Until a real read
    /// lands it holds its default, which is not a level the keyboard has: a
    /// relative adjustment computed from it would write an absolute value the
    /// user never asked for.
    private var hasLevelReading = false
    private let levelLock = NSLock()

    private init() {}

    func start() {
        guard !isRunning else { return }
        isRunning = true
        notifyCurrentLevel()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
    }

    /// Steps the brightness by `delta`, relative to what the keyboard is
    /// actually at.
    ///
    /// The base must be a real level. Before the first hardware reading the
    /// cache still holds its default, which is not a level the keyboard has —
    /// computing `default + delta` from it would write an absolute value the
    /// user never asked for. So an unprimed cache forces a real read first; a
    /// read that fails skips the step rather than writing a guess.
    func adjust(by delta: Float) {
        workerQueue.async {
            let base: Float
            if let cached = self.primedLevel() {
                base = cached
            } else if let read = self.readHardwareLevel() {
                base = read
            } else {
                NSLog("⚠️ Keyboard backlight adjustment skipped: no hardware level reading")
                return
            }
            let target = max(0, min(1, base + delta))
            do {
                try KeyboardBrightnessSensor.setLevel(target)
                let level = self.readHardwareLevel() ?? target
                self.storeLevel(level)
                self.emitChange(level: level)
            } catch {
                // The write failed, so the hardware is still at `base`.
                self.storeLevel(base)
                NSLog("⚠️ Failed to set keyboard backlight: \(error)")
            }
        }
    }

    func setLevel(_ value: Float) {
        let clamped = max(0, min(1, value))
        workerQueue.async {
            do {
                try KeyboardBrightnessSensor.setLevel(clamped)
                let level = (try? KeyboardBrightnessSensor.currentLevel()) ?? clamped
                self.storeLevel(level)
                self.emitChange(level: level)
            } catch {
                // The write failed, so the hardware is still where it was.
                // Read that value back instead of leaving the requested level
                // in the cache: a later relative step must start from what the
                // keyboard is actually at, not from what this write wanted.
                // No change notification here — the level the user sees did
                // not move, and the read refreshes the cache either way.
                _ = self.readHardwareLevel()
                NSLog("⚠️ Failed to set keyboard backlight: \(error)")
            }
        }
    }

    /// The last level read from or written to the hardware. Never blocks.
    var currentLevel: Float {
        levelLock.lock()
        defer { levelLock.unlock() }
        return lastKnownLevel
    }

    /// The cached level, but only once a hardware reading has landed. Nil means
    /// the cache is still holding its default and must not be used as a base.
    private func primedLevel() -> Float? {
        levelLock.lock()
        defer { levelLock.unlock() }
        return hasLevelReading ? lastKnownLevel : nil
    }

    /// A real hardware read, on the calling (worker) queue.
    private func readHardwareLevel() -> Float? {
        guard let level = try? KeyboardBrightnessSensor.currentLevel() else { return nil }
        storeLevel(level)
        return level
    }

    /// Records a level the hardware confirmed. Only real readings and writes
    /// whose result was read back land here — a requested level that the
    /// hardware never accepted must not, or the next relative step would
    /// treat it as the base.
    private func storeLevel(_ level: Float) {
        levelLock.lock()
        lastKnownLevel = level
        hasLevelReading = true
        levelLock.unlock()
    }

    private func notifyCurrentLevel() {
        workerQueue.async {
            // A failed read is not a level: leave the cache untouched rather
            // than filing 0 as one.
            guard let level = self.readHardwareLevel() else { return }
            self.emitChange(level: level)
        }
    }

    private func emitChange(level: Float) {
        guard isRunning else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.onBacklightChange?(level)
            self.notificationCenter.post(name: .keyboardBacklightDidChange, object: nil, userInfo: ["value": level])
        }
    }
}
