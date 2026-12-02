// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenSoundFeedback.swift
//  RecognizeMe
//
//  Audio feedback for the Lock-Screen Notch Island:
//    - Success: bundled `Resources/Sounds/unlock.caf` (falls back to system `unlock.aif` if missing).
//    - Failure: silent by default (visual shake only); optional tone `1162` via `RECOGNIZEME_ENABLE_FAILURE_1162=1`.
//
//  Runs AVAudioPlayer setup on a dedicated background serial queue so CoreAudio HAL never
//  stalls `@MainActor`. Respects `RECOGNIZEME_MUTE_AUDIO=1` for silent testing.
//

import AudioToolbox
import AVFoundation
import Foundation

@MainActor
final class LockScreenSoundFeedback {
    private let backend: LockScreenAudioBackend
    let isMuted: Bool
    /// Failure tone `1162` is disabled by default; opt in via `RECOGNIZEME_ENABLE_FAILURE_1162=1`.
    let enablesFailureTone1162: Bool

    /// Resolves the active unlock audio asset URL (prefers bundled `unlock.caf`).
    nonisolated static func resolveUnlockSoundURL() -> URL? {
        LockScreenAudioBackend.resolveUnlockSoundURL()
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
        self.backend = LockScreenAudioBackend()
        if preloadImmediately && !self.isMuted {
            backend.preload()
        }
    }

    func preloadIfNeeded() {
        guard !isMuted else { return }
        backend.preload()
    }

    /// Plays the bundled `unlock.caf` mechanical click sound on successful authentication.
    func playUnlockClick() {
        guard !isMuted else { return }
        backend.playUnlockClick()
    }

    /// Silent by default; plays system sound `1162` only when `RECOGNIZEME_ENABLE_FAILURE_1162=1`.
    func playFailureSound() {
        guard !isMuted, enablesFailureTone1162 else { return }
        AudioServicesPlaySystemSound(1162)
    }
}

private nonisolated final class LockScreenAudioBackend: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ryo.RecognizeMe.lockScreenAudio", qos: .userInteractive)
    private var unlockPlayer: AVAudioPlayer?

    private static let fallbackSystemUnlockPaths: [String] = [
        "/System/Library/Frameworks/SecurityInterface.framework/Versions/A/Resources/unlock.aif",
        "/System/Library/Frameworks/SecurityInterface.framework/Versions/A/Resources/lockOpening.aif",
    ]

    static func resolveUnlockSoundURL() -> URL? {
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

    func preload() {
        queue.async { [weak self] in
            guard let self, self.unlockPlayer == nil else { return }
            self.unlockPlayer = Self.loadUnlockPlayer()
        }
    }

    func playUnlockClick() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.unlockPlayer == nil {
                self.unlockPlayer = Self.loadUnlockPlayer()
            }
            guard let player = self.unlockPlayer else { return }
            player.currentTime = 0
            player.volume = 0.95
            player.play()
        }
    }

    private static func loadUnlockPlayer() -> AVAudioPlayer? {
        guard let url = resolveUnlockSoundURL(),
              let player = try? AVAudioPlayer(contentsOf: url) else {
            return nil
        }
        player.prepareToPlay()
        return player
    }
}
