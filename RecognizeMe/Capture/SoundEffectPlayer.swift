// SPDX-License-Identifier: GPL-3.0-only
//
//  SoundEffectPlayer.swift
//  RecognizeMe
//
//  Plays enrollment sound effects by cardinal fill order (`CapturedCardinal_First..Fourth`),
//  completion (`EnrollmentCompleted`), and timeout/error (`EnrollmentError`).
//
//  All AVAudioPlayer creation, `prepareToPlay()`, and CoreAudio HAL playback run strictly on
//  a dedicated background serial queue so CoreAudio startup never blocks `@MainActor`.
//

import AVFoundation
import Foundation

enum EnrollmentSoundEffect: Hashable, Sendable {
    case capturedCardinal(CardinalFillOrder)
    case enrollmentCompleted
    case enrollmentError

    var resourceName: String {
        switch self {
        case .capturedCardinal(.first): return "CapturedCardinal_First"
        case .capturedCardinal(.second): return "CapturedCardinal_Second"
        case .capturedCardinal(.third): return "CapturedCardinal_Third"
        case .capturedCardinal(.fourth): return "CapturedCardinal_Fourth"
        case .enrollmentCompleted: return "EnrollmentCompleted"
        case .enrollmentError: return "EnrollmentError"
        }
    }

    static let allEffects: [EnrollmentSoundEffect] = [
        .capturedCardinal(.first),
        .capturedCardinal(.second),
        .capturedCardinal(.third),
        .capturedCardinal(.fourth),
        .enrollmentCompleted,
        .enrollmentError,
    ]
}

@MainActor
final class SoundEffectPlayer {
    private let backend: AudioPlaybackBackend
    private let isMutedForTests: Bool

    init(muted: Bool? = nil, preloadImmediately: Bool = false) {
        if let muted {
            self.isMutedForTests = muted
        } else {
            #if DEBUG
            self.isMutedForTests = ProcessInfo.processInfo.environment["RECOGNIZEME_MUTE_AUDIO"] == "1"
            #else
            self.isMutedForTests = false
            #endif
        }
        self.backend = AudioPlaybackBackend()
        if preloadImmediately && !self.isMutedForTests {
            preloadAll()
        }
    }

    func preloadAll() {
        guard !isMutedForTests else { return }
        let urls = Dictionary(
            uniqueKeysWithValues: EnrollmentSoundEffect.allEffects.compactMap { effect in
                resolveURL(for: effect).map { (effect.resourceName, $0) }
            }
        )
        backend.preload(urls: urls)
    }

    func play(_ effect: EnrollmentSoundEffect) {
        guard !isMutedForTests else { return }
        let url = resolveURL(for: effect)
        backend.play(key: effect.resourceName, fallbackURL: url)
    }

    func stopAll() {
        backend.stopAll()
    }

    /// Stops playback and releases preloaded `AVAudioPlayer` buffers when enrollment finishes or closes.
    func unloadAll() {
        backend.unloadAll()
    }

    /// Resolves WAV URLs from `Resources/Sounds/` (folder reference) or root `Contents/Resources/`.
    func resolveURL(for effect: EnrollmentSoundEffect) -> URL? {
        if let url = Bundle.main.url(
            forResource: effect.resourceName,
            withExtension: "wav",
            subdirectory: "Sounds"
        ) {
            return url
        }
        return Bundle.main.url(
            forResource: effect.resourceName,
            withExtension: "wav"
        )
    }

    var loadedEffectCount: Int {
        backend.loadedEffectCount
    }
}

/// Non-isolated CoreAudio playback worker so `AVAudioPlayer` setup and `AudioDeviceStart` never stall `@MainActor`.
private nonisolated final class AudioPlaybackBackend: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ryo.RecognizeMe.soundEffects", qos: .userInteractive)
    private let stateLock = NSLock()
    private var players: [String: AVAudioPlayer] = [:]
    private var _loadedCount: Int = 0
    private var stopGeneration: UInt64 = 0

    var loadedEffectCount: Int {
        stateLock.lock()
        let count = _loadedCount
        stateLock.unlock()
        return count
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
            self.stateLock.lock()
            self._loadedCount = self.players.count
            self.stateLock.unlock()
        }
    }

    func play(key: String, fallbackURL: URL?) {
        stateLock.lock()
        let gen = stopGeneration
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let currentGen = self.stopGeneration
            self.stateLock.unlock()
            guard currentGen == gen else { return }

            if self.players[key] == nil, let url = fallbackURL,
               let player = try? AVAudioPlayer(contentsOf: url) {
                self.players[key] = player
                self.stateLock.lock()
                self._loadedCount = self.players.count
                self.stateLock.unlock()
            }

            guard let player = self.players[key] else { return }
            player.currentTime = 0
            player.play()
        }
    }

    func stopAll() {
        stateLock.lock()
        stopGeneration &+= 1
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            for player in self.players.values where player.isPlaying {
                player.stop()
            }
        }
    }

    func unloadAll() {
        stateLock.lock()
        stopGeneration &+= 1
        stateLock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            for player in self.players.values where player.isPlaying {
                player.stop()
            }
            self.players.removeAll()
            self.stateLock.lock()
            self._loadedCount = 0
            self.stateLock.unlock()
        }
    }
}
