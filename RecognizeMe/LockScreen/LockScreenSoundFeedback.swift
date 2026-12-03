// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenSoundFeedback.swift
//  RecognizeMe
//
//  Shared non-isolated serial `AVAudioPlayer` playback backend (`QueuedAudioEffectBackend`)
//  plus Lock-Screen Notch Island audio feedback (`LockScreenSoundFeedback`):
//    - Success: bundled `Resources/Sounds/unlock.caf` (falls back to system `unlock.aif` if missing).
//    - Failure: silent by default (visual shake only); optional tone `1162` via `RECOGNIZEME_ENABLE_FAILURE_1162=1`.
//
//  All `AVAudioPlayer` setup, `prepareToPlay()`, and CoreAudio HAL playback run strictly on
//  a dedicated background serial queue so CoreAudio startup never stalls `@MainActor`.
//

import AudioToolbox
import AVFoundation
import Foundation
import Synchronization

/// Shared non-isolated CoreAudio playback worker used by both `SoundEffectPlayer` and `LockScreenSoundFeedback`
/// so `AVAudioPlayer` setup and `AudioDeviceStart` never stall `@MainActor`.
nonisolated final class QueuedAudioEffectBackend: @unchecked Sendable {
    private struct CounterState: Sendable {
        var loadedCount: Int = 0
        var stopGeneration: UInt64 = 0
    }

    private let queue: DispatchQueue
    private let state = Mutex<CounterState>(CounterState())
    private var players: [String: AVAudioPlayer] = [:]

    init(queueLabel: String) {
        self.queue = DispatchQueue(label: queueLabel, qos: .userInteractive)
    }

    var loadedEffectCount: Int {
        state.withLock { $0.loadedCount }
    }

    func preload(urls: [String: URL]) {
        queue.async { [weak self] in
            guard let self else { return }
            for (key, url) in urls {
                if self.players[key] != nil { continue }
                if let player = try? AVAudioPlayer(contentsOf: url) {
                    player.prepareToPlay()
                    self.players[key] = player
                }
            }
            let count = self.players.count
            self.state.withLock { $0.loadedCount = count }
        }
    }

    func play(key: String, fallbackURL: URL?, volume: Float? = nil) {
        let gen = state.withLock { $0.stopGeneration }

        queue.async { [weak self] in
            guard let self else { return }
            let currentGen = self.state.withLock { $0.stopGeneration }
            guard currentGen == gen else { return }

            if self.players[key] == nil, let url = fallbackURL,
               let player = try? AVAudioPlayer(contentsOf: url) {
                player.prepareToPlay()
                self.players[key] = player
                let count = self.players.count
                self.state.withLock { $0.loadedCount = count }
            }

            guard let player = self.players[key] else { return }
            player.currentTime = 0
            if let volume {
                player.volume = volume
            }
            player.play()
        }
    }

    func stopAll() {
        state.withLock { $0.stopGeneration &+= 1 }

        queue.async { [weak self] in
            guard let self else { return }
            for player in self.players.values where player.isPlaying {
                player.stop()
            }
        }
    }

    func unloadAll() {
        state.withLock { $0.stopGeneration &+= 1 }

        queue.async { [weak self] in
            guard let self else { return }
            for player in self.players.values where player.isPlaying {
                player.stop()
            }
            self.players.removeAll()
            self.state.withLock { $0.loadedCount = 0 }
        }
    }
}

@MainActor
final class LockScreenSoundFeedback {
    private static let unlockKey = "unlock"
    nonisolated private static let fallbackSystemUnlockPaths: [String] = [
        "/System/Library/Frameworks/SecurityInterface.framework/Versions/A/Resources/unlock.aif",
        "/System/Library/Frameworks/SecurityInterface.framework/Versions/A/Resources/lockOpening.aif",
    ]

    private let backend = QueuedAudioEffectBackend(queueLabel: "ryo.RecognizeMe.lockScreenAudio")
    let isMuted: Bool
    /// Failure tone `1162` is disabled by default; opt in via `RECOGNIZEME_ENABLE_FAILURE_1162=1`.
    let enablesFailureTone1162: Bool

    /// Resolves the active unlock audio asset URL (prefers bundled `unlock.caf`).
    nonisolated static func resolveUnlockSoundURL() -> URL? {
        let fm = FileManager.default

        #if DEBUG
        // 1. Explicit environment override (Debug / test harnesses only).
        if let envDir = ProcessInfo.processInfo.environment["RECOGNIZEME_SOUNDS_DIR"], !envDir.isEmpty {
            let candidate = URL(fileURLWithPath: envDir, isDirectory: true).appendingPathComponent("unlock.caf")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        #endif

        // 2. App bundle `Contents/Resources/Sounds/unlock.caf` (Xcode folder reference `Resources/Sounds`).
        if let url = Bundle.main.url(forResource: "unlock", withExtension: "caf", subdirectory: "Sounds") {
            return url
        }
        if let url = Bundle.main.url(forResource: "unlock", withExtension: "caf") {
            return url
        }
        if let resURL = Bundle.main.resourceURL {
            let direct = resURL.appendingPathComponent("Sounds/unlock.caf")
            if fm.fileExists(atPath: direct.path) { return direct }
        }

        #if DEBUG
        // 3. Development workspace relative fallback (Debug / unbundled CLI binary only).
        let devFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources/Sounds/unlock.caf")
        if fm.fileExists(atPath: devFallback.path) { return devFallback }
        #endif

        // 4. Last-resort SIP-protected macOS system unlock sound fallback.
        for path in fallbackSystemUnlockPaths where fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    init(muted: Bool? = nil, preloadImmediately: Bool = false) {
        if let muted {
            self.isMuted = muted
        } else {
            #if DEBUG
            self.isMuted = ProcessInfo.processInfo.environment["RECOGNIZEME_MUTE_AUDIO"] == "1"
            #else
            self.isMuted = false
            #endif
        }
        #if DEBUG
        self.enablesFailureTone1162 = ProcessInfo.processInfo.environment["RECOGNIZEME_ENABLE_FAILURE_1162"] == "1"
        #else
        self.enablesFailureTone1162 = false
        #endif
        if preloadImmediately && !self.isMuted {
            preloadIfNeeded()
        }
    }

    func preloadIfNeeded() {
        guard !isMuted, let url = Self.resolveUnlockSoundURL() else { return }
        backend.preload(urls: [Self.unlockKey: url])
    }

    /// Plays the bundled `unlock.caf` mechanical click sound on successful authentication.
    func playUnlockClick() {
        guard !isMuted else { return }
        backend.play(key: Self.unlockKey, fallbackURL: Self.resolveUnlockSoundURL(), volume: 0.95)
    }

    /// Silent by default; plays system sound `1162` only when `RECOGNIZEME_ENABLE_FAILURE_1162=1`.
    func playFailureSound() {
        guard !isMuted, enablesFailureTone1162 else { return }
        AudioServicesPlaySystemSound(1162)
    }
}
