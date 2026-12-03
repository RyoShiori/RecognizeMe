// SPDX-License-Identifier: GPL-3.0-only
//
//  SoundEffectPlayer.swift
//  RecognizeMe
//
//  Plays enrollment sound effects by cardinal fill order (`CapturedCardinal_First..Fourth`),
//  completion (`EnrollmentCompleted`), and timeout/error (`EnrollmentError`), delegating
//  background serial CoreAudio playback to `QueuedAudioEffectBackend`.
//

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
    private let backend = QueuedAudioEffectBackend(queueLabel: "ryo.RecognizeMe.soundEffects")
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
        backend.play(key: effect.resourceName, fallbackURL: resolveURL(for: effect))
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
