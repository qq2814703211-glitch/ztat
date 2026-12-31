/*
 * Atoll (DynamicIsland)
 * Original work Copyright (C) 2026 ZephyrCodesStuff (https://github.com/ZephyrCodesStuff/rtaudio)
 * Modified work Copyright (C) 2026 Atoll Contributors
 *
 * CoreAudio tap for capturing real-time audio from music applications.
 * Uses macOS 14.2+ Process Tap API for efficient audio capture.
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This file is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program. If not, see <https://www.gnu.org/licenses/>.
 */

import AppKit
import AudioToolbox
import CoreAudio
// ZTAT-PATCH: Import CAudioBridge C++ FFT bridge module for SwiftPM build.
import CAudioBridge
import Defaults
import simd
import os
import os.log

private let audioTapLog = OSLog(subsystem: "dev.ztat.app.island", category: "AudioTap")

// Debug: track callback invocations
private var callbackCount: Int = 0

// CoreAudio fires this on a high-priority background real-time thread.
let audioIOProc: AudioDeviceIOProc = {
    inDevice, inNow, inInputData, inInputTime, outOutputData, inOutputTime, clientData in

    guard let clientData = clientData else { return noErr }
    let scanner = Unmanaged<AudioTap>.fromOpaque(clientData).takeUnretainedValue()

    if scanner.isPaused { return noErr }

    let mutableInputData = UnsafeMutablePointer(mutating: inInputData)
    let bufferList = UnsafeMutableAudioBufferListPointer(mutableInputData)

    if let firstBuffer = bufferList.first, let data = firstBuffer.mData {
        // CoreAudio gives us byte size, divide by 4 (Float size) to get array length
        let floatCount = Int32(firstBuffer.mDataByteSize) / Int32(MemoryLayout<Float>.size)

        let floatData = data.assumingMemoryBound(to: Float.self)

        // Pass the mono array directly to C++
        scanner.bridge.processBuffer(floatData, count: floatCount)
        
        // Debug: log periodically with audio level info
        callbackCount += 1
        if callbackCount % 1000 == 0 {
            // Calculate max absolute value in buffer to check if audio is present
            var maxVal: Float = 0.0
            for i in 0..<Int(floatCount) {
                let absVal = abs(floatData[i])
                if absVal > maxVal { maxVal = absVal }
            }
            os_log(.debug, log: audioTapLog, "🔊 Audio callback fired %d times, buffer size: %d, max amplitude: %f", callbackCount, floatCount, maxVal)
        }
    }

    return noErr
}

// ZTAT-PATCH: Provide CoreAudio process lookup helpers (macOS 14.2+) directly in ZtatIsland
// so both AudioTap and TidalController compile cleanly with .macOS(.v14) deployment target.
enum AudioProcessQuery {
    static func processObjectIDs() -> [AudioObjectID] {
        guard #available(macOS 14.2, *) else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0

        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else {
            return []
        }

        var processObjects = [AudioObjectID](
            repeating: kAudioObjectUnknown,
            count: Int(size) / MemoryLayout<AudioObjectID>.size
        )
        guard AudioObjectGetPropertyData(
            systemObject, &address, 0, nil, &size, &processObjects
        ) == noErr else {
            return []
        }

        return processObjects.filter { $0 != kAudioObjectUnknown }
    }

    static func processObject(for pid: pid_t) -> AudioObjectID? {
        guard #available(macOS 14.2, *) else { return nil }
        var audioObjectID: AudioObjectID = kAudioObjectUnknown
        var pidValue = pid
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let qualifierSize = UInt32(MemoryLayout<pid_t>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            qualifierSize,
            &pidValue,
            &size,
            &audioObjectID
        )
        guard status == noErr, audioObjectID != kAudioObjectUnknown else { return nil }
        return audioObjectID
    }

    static func bundleIdentifier(for processObject: AudioObjectID) -> String? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedBundleIdentifier: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(
            processObject, &address, 0, nil, &size, &unmanagedBundleIdentifier
        ) == noErr, let unmanagedBundleIdentifier else {
            return nil
        }
        return unmanagedBundleIdentifier.takeRetainedValue() as String
    }

    static func pid(for processObject: AudioObjectID) -> pid_t? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(
            processObject, &address, 0, nil, &size, &pid
        ) == noErr else {
            return nil
        }
        return pid
    }

    static func isRunningOutput(_ processObject: AudioObjectID) -> Bool {
        guard #available(macOS 14.2, *) else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(
            processObject, &address, 0, nil, &size, &value
        ) == noErr else {
            return false
        }
        return value != 0
    }
}

// These four lookups moved to `AudioProcessQuery` when the per-app volume
// taps started needing the same reads. They stay here as thin wrappers so the
// call sites below read the way they always have.
private func getAudioObjectID(for pid: pid_t) -> AudioObjectID? {
    AudioProcessQuery.processObject(for: pid)
}

private func getAudioProcessObjectIDs() -> [AudioObjectID] {
    AudioProcessQuery.processObjectIDs()
}

private func getBundleIdentifier(for audioProcessObject: AudioObjectID) -> String? {
    AudioProcessQuery.bundleIdentifier(for: audioProcessObject)
}

private func getPID(for audioProcessObject: AudioObjectID) -> pid_t? {
    AudioProcessQuery.pid(for: audioProcessObject)
}

enum AudioTapTargetMatcher {
    /// CoreAudio exposes helper processes separately from their parent app. A
    /// player such as TIDAL therefore appears as `com.tidal.desktop.player`
    /// even though the app selected by the user is `com.tidal.desktop`.
    static func targetBundleIdentifier(
        for audioProcessBundleIdentifier: String,
        among targetBundleIdentifiers: [String]
    ) -> String? {
        let processIdentifier = audioProcessBundleIdentifier.lowercased()
        return targetBundleIdentifiers.first { targetIdentifier in
            let normalizedTarget = targetIdentifier.lowercased()
            return processIdentifier == normalizedTarget
                || processIdentifier.hasPrefix(normalizedTarget + ".")
        }
    }
}

/// Singleton class for real-time audio capture from music apps
class AudioTap: NSObject {
    static let shared = AudioTap()
    
    let bridge = AudioBridge()
    var isPaused: Bool = false
    private var displayMagnitudes: [Float] = Array(repeating: 0, count: 6)

    // CoreAudio stuff
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID? = nil
    private var captureIsRunning = false
    private var updateTimer: Timer?
    
    // Serial queue to prevent race conditions
    private let audioQueue = DispatchQueue(label: "dev.ztat.island.audiotap", qos: .userInitiated)
    
    // ZTAT-PATCH: Host start/stop/restart requests run on the main queue. The session
    // is read by audioQueue too and must be retired before stop waits on that queue.
    private struct CaptureSession {
        var generation: UInt64 = 0
        var isActive = false
    }
    private let captureSession = OSAllocatedUnfairLock(initialState: CaptureSession())
    private var pendingRestartWorkItem: DispatchWorkItem?
    private let enqueueAudio: (@escaping @Sendable () -> Void) -> Void
    private let syncAudio: (@escaping @Sendable () -> Void) -> Void
    private let isWaveformEnabled: @Sendable () -> Bool
    private let scheduleRestart: (TimeInterval, DispatchWorkItem) -> Void

    struct CaptureEffects {
        let start: @Sendable () -> Void
        let stop: @Sendable () -> Void
    }
    private let captureEffects: CaptureEffects?

    private let targetBundleIDs = [
        "com.apple.Music",
        "com.spotify.client",
        "com.amazon.music",
        "com.netease.163music",
        "com.tencent.QQMusicMac",
        "sh.cider.genten.mac",
        "com.apple.Safari",
        "com.tidal.desktop",
        "tv.plex.plexamp",
        "com.roon.Roon",
        "com.audirvana.Audirvana-Studio",
        "com.vox.vox",
        "com.coppertino.Vox",
    ]

    init(
        enqueueAudio: ((@escaping @Sendable () -> Void) -> Void)? = nil,
        syncAudio: ((@escaping @Sendable () -> Void) -> Void)? = nil,
        isWaveformEnabled: @escaping @Sendable () -> Bool = { Defaults[.enableRealTimeWaveform] },
        scheduleRestart: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        },
        captureEffects: CaptureEffects? = nil
    ) {
        let queue = audioQueue
        self.enqueueAudio = enqueueAudio ?? { queue.async(execute: $0) }
        self.syncAudio = syncAudio ?? { queue.sync(execute: $0) }
        self.isWaveformEnabled = isWaveformEnabled
        self.scheduleRestart = scheduleRestart
        self.captureEffects = captureEffects
        super.init()
    }

    private func updateSmoothedMagnitudes() {
        let nsMagnitudes = bridge.getSmoothedMagnitudes()
        let targetLevels = nsMagnitudes.map { $0.floatValue }
        
        let smoothingFactor: Float = 0.4
        
        for i in 0..<min(targetLevels.count, displayMagnitudes.count) {
            let difference = targetLevels[i] - displayMagnitudes[i]
            displayMagnitudes[i] += difference * smoothingFactor
        }
    }

    func getSmoothedMagnitudes() -> [Float] {
        return displayMagnitudes
    }

    /// Bumped by every stop. A deferred start (waiting for the aggregate device to come
    /// alive) only proceeds if no stop or restart has happened since it was scheduled.
    /// Only touched on `audioQueue`.
    private var captureGeneration = 0
    private var aliveListener: AudioObjectPropertyListenerBlock?
    private var aliveListenerDeviceID: AudioObjectID = kAudioObjectUnknown

    private var activeCaptureGeneration: UInt64? {
        captureSession.withLock { $0.isActive ? $0.generation : nil }
    }

    /// Enqueue directly so host start stays ordered with stop on the serial audio queue.
    func startCapture() {
        let generation = captureSession.withLock { session in
            if !session.isActive {
                session.generation &+= 1
                session.isActive = true
            }
            return session.generation
        }
        enqueueAudio { [weak self] in
            guard let self, self.activeCaptureGeneration == generation,
                  self.isWaveformEnabled() else { return }
            if self.captureEffects == nil { self.installProcessListListener(in: generation) }
            self.startCaptureSync(in: generation)
        }
    }

    /// The target process objects the last start attempt was built for. Only touched on
    /// `audioQueue`.
    private var attemptedProcessObjects = Set<AudioObjectID>()
    private var processListListener: AudioObjectPropertyListenerBlock?

    private static var processObjectListAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    /// A tap is bound to the process objects that existed when it was built. A player that
    /// only registers with CoreAudio when it first plays, a helper process spawned for
    /// playback, or a player relaunched after Atoll started would otherwise never be tapped
    /// and the waveform would stay as static dots. Rebuild when the set of target processes
    /// actually changes.
    private func installProcessListListener(in generation: UInt64) {
        guard processListListener == nil else { return }
        var address = Self.processObjectListAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.activeCaptureGeneration == generation,
                  self.isWaveformEnabled() else { return }
            let targets = Set(self.resolveTargetProcessObjects(verbose: false))
            guard targets != self.attemptedProcessObjects else { return }
            print("🔄 [AudioTap] Target audio processes changed, rebuilding tap")
            DispatchQueue.main.async { [weak self] in
                // The CoreAudio listener was installed by this specific session.
                self?.scheduleCaptureRestart(in: generation)
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, audioQueue, listener
        )
        if status == noErr {
            processListListener = listener
        } else {
            print("⚠️ [AudioTap] Could not observe audio process list (\(status))")
        }
    }

    private func removeProcessListListener() {
        guard let processListListener else { return }
        var address = Self.processObjectListAddress
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, audioQueue, processListListener
        )
        self.processListListener = nil
    }
    
    private func startCaptureSync(in generation: UInt64) {
        guard activeCaptureGeneration == generation, isWaveformEnabled() else { return }
        if let captureEffects {
            captureEffects.start()
            return
        }
        // ZTAT-PATCH: Guard macOS 14.2+ CoreAudio Process Tap APIs for .macOS(.v14) deployment target.
        guard #available(macOS 14.2, *) else {
            print("⚠️ [AudioTap] CoreAudio Process Tap requires macOS 14.2 or newer")
            return
        }

        guard !captureIsRunning else {
            print("⚠️ [AudioTap] Capture already running, skipping start")
            return
        }

        let sortedTargetProcessObjects = resolveTargetProcessObjects(verbose: true)
        attemptedProcessObjects = Set(sortedTargetProcessObjects)

        if sortedTargetProcessObjects.isEmpty {
            print("⚠️ [AudioTap] None of our target apps are running right now.")
            return
        }

        let description = CATapDescription()
        description.processes = sortedTargetProcessObjects
        description.isMixdown = true
        description.isMono = true

        print("📋 [AudioTap] Creating tap for \(sortedTargetProcessObjects.count) processes: \(sortedTargetProcessObjects)")

        tapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else {
            print("🛑 [AudioTap] Tap Error: \(status) (\(fourCharCodeToString(status)))")
            return
        }
        print("✅ [AudioTap] Created process tap with ID: \(tapID)")

        // Get the tap's unique hardware UID
        var tapUID: CFString = "" as CFString
        var propertySize = UInt32(MemoryLayout<CFString>.stride)
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        status = withUnsafeMutablePointer(to: &tapUID) { uidPtr in
            AudioObjectGetPropertyData(tapID, &propertyAddress, 0, nil, &propertySize, uidPtr)
        }
        guard status == noErr else {
            print("🛑 [AudioTap] UID Error: \(status) (\(fourCharCodeToString(status)))")
            cleanupPartialSetup()
            return
        }
        print("✅ [AudioTap] Got tap UID: \(tapUID)")

        // Create the Aggregate Device (a "virtual microphone" that we can route the tap into)
        let tapList = [[kAudioSubTapUIDKey: tapUID]]
        let aggregateDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "ztat_Virtual_Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,  // Hides it from the user's sound settings
            kAudioAggregateDeviceTapListKey: tapList,
        ]

        aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(
            aggregateDict as CFDictionary, &aggregateDeviceID)
        guard status == noErr else {
            print("🛑 [AudioTap] Aggregate Error: \(status) (\(fourCharCodeToString(status)))")
            cleanupPartialSetup()
            return
        }
        print("✅ [AudioTap] Created aggregate device with ID: \(aggregateDeviceID)")

        // Bind the Callback to the device
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        status = AudioDeviceCreateIOProcID(aggregateDeviceID, audioIOProc, selfPointer, &ioProcID)

        guard status == noErr, let validIOProcID = ioProcID else {
            print("🛑 [AudioTap] IOProc Error: \(status) (\(fourCharCodeToString(status)))")
            cleanupPartialSetup()
            return
        }
        print("✅ [AudioTap] Created IO proc")

        // From here on the tap, aggregate and IOProc exist, so a stop must tear them down
        // even if IO has not started yet.
        captureIsRunning = true

        // A freshly created aggregate is not necessarily alive yet, and starting IO before it
        // is yields silent buffers for as long as the tap lives: the waveform sits flat until
        // something happens to rebuild it. Start on the alive transition instead.
        if Self.isDeviceAlive(aggregateDeviceID) {
            startIO(validIOProcID, in: generation)
        } else {
            startIOWhenAlive(validIOProcID, in: generation)
        }
    }

    /// Process objects of the running target players, sorted so the same set always builds
    /// the same tap description.
    private func resolveTargetProcessObjects(verbose: Bool) -> [AudioObjectID] {
        var targetProcessObjects = Set<AudioObjectID>()
        var bundleIdentifierByProcessObject: [AudioObjectID: String] = [:]

        // AirPods/Bluetooth output + Spotify don't mix: process-tapping Spotify into our
        // private aggregate device disturbs the system Now Playing / AVRCP session, so the
        // AirPods pause gesture finds no target and macOS falls back to Siri. Spotify is
        // controlled via AppleScript and registers weakly with MediaRemote, which is why
        // only it is affected (Apple Music etc. stay registered). While a Bluetooth route is
        // active, skip tapping Spotify to preserve media control — the visualizer stays live
        // for Spotify on wired/built-in output and for every other app on any output.
        let bluetoothOutputActive = AudioRouteManager.shared.isDefaultOutputBluetooth()

        // Enumerate CoreAudio's process objects rather than relying only on
        // NSRunningApplication. Electron players commonly render and play from
        // nested helpers; TIDAL, for example, emits audio from
        // `com.tidal.desktop.player`, while its main app PID has no audio object.
        for processObject in getAudioProcessObjectIDs() {
            guard let processBundleIdentifier = getBundleIdentifier(for: processObject),
                  let targetBundleIdentifier = AudioTapTargetMatcher.targetBundleIdentifier(
                    for: processBundleIdentifier,
                    among: targetBundleIDs
                  ) else {
                continue
            }

            if shouldSkipSpotifyTap(
                bundleIdentifier: targetBundleIdentifier,
                bluetoothOutputActive: bluetoothOutputActive
            ) {
                if verbose { print("⏭️ [AudioTap] Bluetooth output active — skipping Spotify tap to preserve AirPods media control") }
                continue
            }

            targetProcessObjects.insert(processObject)
            bundleIdentifierByProcessObject[processObject] = processBundleIdentifier
            if verbose {
                let pidDescription = getPID(for: processObject).map(String.init) ?? "unknown"
                print("🎯 [AudioTap] Found audio process \(processBundleIdentifier) with PID: \(pidDescription), AudioObjectID: \(processObject)")
            }
        }

        // Preserve the previous PID translation as a fallback for applications
        // whose CoreAudio process does not publish a bundle identifier.
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleIdentifier = app.bundleIdentifier,
                  targetBundleIDs.contains(bundleIdentifier) else { continue }
            if shouldSkipSpotifyTap(
                bundleIdentifier: bundleIdentifier,
                bluetoothOutputActive: bluetoothOutputActive
            ) {
                continue
            }
            if let processObject = getAudioObjectID(for: app.processIdentifier),
               targetProcessObjects.insert(processObject).inserted {
                bundleIdentifierByProcessObject[processObject] = bundleIdentifier
                if verbose { print("🎯 [AudioTap] Found \(app.localizedName ?? "App") with PID: \(app.processIdentifier), AudioObjectID: \(processObject)") }
            }
        }

        return targetProcessObjects.sorted { lhs, rhs in
            let lhsBundleIdentifier = bundleIdentifierByProcessObject[lhs]?.lowercased() ?? ""
            let rhsBundleIdentifier = bundleIdentifierByProcessObject[rhs]?.lowercased() ?? ""
            return lhsBundleIdentifier == rhsBundleIdentifier
                ? lhs < rhs
                : lhsBundleIdentifier < rhsBundleIdentifier
        }
    }

    private static var deviceIsAliveAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func isDeviceAlive(_ deviceID: AudioObjectID) -> Bool {
        guard deviceID != kAudioObjectUnknown else { return false }
        var address = deviceIsAliveAddress
        var isAlive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isAlive)
        return status == noErr && isAlive != 0
    }

    private func startIOWhenAlive(_ ioProcID: AudioDeviceIOProcID, in generation: UInt64) {
        let expectedGeneration = captureGeneration
        let deviceID = aggregateDeviceID
        var address = Self.deviceIsAliveAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self,
                  self.captureGeneration == expectedGeneration,
                  self.aggregateDeviceID == deviceID,
                  Self.isDeviceAlive(deviceID) else { return }
            self.removeAliveListener()
            self.startIO(ioProcID, in: generation)
        }

        let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, audioQueue, listener)
        guard status == noErr else {
            // Nothing else would start IO, so start now; flat buffers recover on the next rebuild.
            print("⚠️ [AudioTap] Could not observe aggregate readiness (\(status)), starting now")
            startIO(ioProcID, in: generation)
            return
        }
        aliveListener = listener
        aliveListenerDeviceID = deviceID
        print("⏳ [AudioTap] Waiting for aggregate device to become alive")

        // It may have come alive between the first check and installing the listener.
        if Self.isDeviceAlive(deviceID) {
            removeAliveListener()
            startIO(ioProcID, in: generation)
        }
    }

    private func removeAliveListener() {
        guard let aliveListener, aliveListenerDeviceID != kAudioObjectUnknown else { return }
        var address = Self.deviceIsAliveAddress
        AudioObjectRemovePropertyListenerBlock(aliveListenerDeviceID, &address, audioQueue, aliveListener)
        self.aliveListener = nil
        aliveListenerDeviceID = kAudioObjectUnknown
    }

    private func startIO(_ ioProcID: AudioDeviceIOProcID, in generation: UInt64) {
        guard activeCaptureGeneration == generation, isWaveformEnabled() else { return }
        let status = AudioDeviceStart(aggregateDeviceID, ioProcID)
        guard status == noErr else {
            print("🛑 [AudioTap] Start Error: \(status) (\(fourCharCodeToString(status)))")
            stopCaptureSync()
            return
        }

        callbackCount = 0
        
        // ZTAT-PATCH: Use block-based Timer with [weak self] to eliminate strong target capture.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.activeCaptureGeneration == generation else { return }
            self.updateTimer?.invalidate()
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                self?.updateSmoothedMagnitudes()
            }
            timer.tolerance = 0.005
            RunLoop.main.add(timer, forMode: .common)
            self.updateTimer = timer
        }

        print("🟢 [AudioTap] CoreAudio CATap flowing through Aggregate Device!")
    }

    private func shouldSkipSpotifyTap(
        bundleIdentifier: String,
        bluetoothOutputActive: Bool
    ) -> Bool {
        bluetoothOutputActive
            && bundleIdentifier.caseInsensitiveCompare(SpotifyController.bundleIdentifier) == .orderedSame
    }
    
    private func cleanupPartialSetup() {
        removeAliveListener()
        if let validIOProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceDestroyIOProcID(aggregateDeviceID, validIOProcID)
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }
        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
        }
        tapID = kAudioObjectUnknown
        aggregateDeviceID = kAudioObjectUnknown
        ioProcID = nil
        
        DispatchQueue.main.async { [weak self] in
            self?.updateTimer?.invalidate()
            self?.updateTimer = nil
        }
    }

    func restartCapture() {
        guard let generation = activeCaptureGeneration else { return }
        scheduleCaptureRestart(in: generation)
    }

    private func scheduleCaptureRestart(in generation: UInt64) {
        guard activeCaptureGeneration == generation, isWaveformEnabled() else { return }
        pendingRestartWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.activeCaptureGeneration == generation else { return }
            self.enqueueAudio { [weak self] in
                // Cancelling the debounce item cannot revoke work already handed to audioQueue.
                guard let self, self.activeCaptureGeneration == generation else { return }
                print("🔄 [AudioTap] Restarting capture...")
                self.stopCaptureSync()
                // Give CoreAudio time to release resources; start rechecks session and preference.
                Thread.sleep(forTimeInterval: 0.1)
                self.startCaptureSync(in: generation)
            }
        }
        pendingRestartWorkItem = workItem
        scheduleRestart(0.5, workItem)
    }

    func stopCapture() {
        // Retire before draining audioQueue, including any work already handed off by the debounce.
        captureSession.withLock { $0.isActive = false }
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil

        syncAudio { [weak self] in
            self?.removeProcessListListener()
            self?.stopCaptureSync()
        }

        // ZTAT-PATCH: Ensure updateTimer is always invalidated cleanly on stopCapture() even if capture wasn't running.
        if Thread.isMainThread {
            updateTimer?.invalidate()
            updateTimer = nil
            displayMagnitudes = Array(repeating: 0, count: 6)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.updateTimer?.invalidate()
                self?.updateTimer = nil
                self?.displayMagnitudes = Array(repeating: 0, count: 6)
            }
        }
    }
    
    private func stopCaptureSync() {
        // Invalidate any start still waiting for the aggregate to come alive.
        captureGeneration &+= 1
        if let captureEffects {
            captureEffects.stop()
            return
        }
        removeAliveListener()

        guard captureIsRunning else { return }

        // Stop listening
        if let validIOProcID = ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateDeviceID, validIOProcID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, validIOProcID)
        }

        // Destroy resources
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
        }

        if tapID != kAudioObjectUnknown {
            if #available(macOS 14.2, *) {
                AudioHardwareDestroyProcessTap(tapID)
            }
        }

        tapID = kAudioObjectUnknown
        aggregateDeviceID = kAudioObjectUnknown
        ioProcID = nil
        captureIsRunning = false
        
        DispatchQueue.main.async { [weak self] in
            self?.updateTimer?.invalidate()
            self?.updateTimer = nil
            // Reset display magnitudes safely on main thread
            self?.displayMagnitudes = Array(repeating: 0, count: 6)
        }

        print("🔴 [AudioTap] CoreAudio CATap capture stopped")
    }
    
    var isCapturing: Bool {
        captureIsRunning
    }

    deinit {
        stopCaptureSync()
    }
}

// Helper to convert OSStatus to readable string
private func fourCharCodeToString(_ code: OSStatus) -> String {
    let bytes = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF)
    ]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
    return String(code)
}
