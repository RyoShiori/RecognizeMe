// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenEdgeLightStateMachine.swift
//  RecognizeMe
//
//  Deterministic state machine, system Edge Light active reader, and privacy-safe password typing
//  detector governing the self-drawn Lock-Screen Edge Light overlay.
//
//  Turn-on rule (all 4 must hold simultaneously):
//    1. User setting `edgeLightEnabled == true`
//    2. Lock-screen face recognition session is active (`isAuthSessionActive == true`)
//    3. System Edge Light is NOT active (`isSystemEdgeLightActive == false`)
//    4. Low-light determination is active (`isLowLight == true`, ALS branch primary)
//       AND neither unlock nor password typing has occurred in this lock cycle.
//
//  Turn-off rule (ANY of the 6 conditions extinguishes immediately):
//    1. System Edge Light becomes active (`systemEdgeLightActive`)
//    2. Unlock succeeded (`unlockSucceeded`)
//    3. Recognition session ended or timed out (`sessionEndedOrTimedOut`)
//    4. User started typing password (`userStartedTypingPassword`)
//    5. Low-light condition cleared (`lowLightCleared`)
//    6. Setting switch disabled (`settingDisabled`)
//

import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore
import Synchronization

// MARK: - Lighting Signal Provenance & Turn-Off Reasons

nonisolated enum EdgeLightLightingSource: String, Codable, Equatable, Sendable {
    case alsHID = "als_hid"
    case luminanceFallback = "luma_fallback"
    case none = "none"
}

/// Explicit machine-readable reason why Edge Light extinguished (matches the 6 brief turn-off conditions 1:1).
nonisolated enum EdgeLightTurnOffReason: String, Codable, Equatable, CaseIterable, Sendable {
    /// Condition 1: System macOS Edge Light (`AVCaptureDevice.isEdgeLightActive`) became true.
    case systemEdgeLightActive = "system_edge_light_active"
    /// Condition 2: Lock screen unlocked (Face ID or manual Touch ID / password).
    case unlockSucceeded = "unlock_succeeded"
    /// Condition 3: Lock-screen recognition session ended, yielded, paused, or timed out.
    case sessionEndedOrTimedOut = "session_ended_or_timed_out"
    /// Condition 4: User began typing a password into the lock-screen password box.
    case userStartedTypingPassword = "user_started_typing_password"
    /// Condition 5: Ambient light rose past the hysteresis exit threshold (low-light cleared).
    case lowLightCleared = "low_light_cleared"
    /// Condition 6: User disabled the Edge Light toggle in System Settings.
    case settingDisabled = "setting_disabled"

    /// Whether this turn-off condition should extinguish immediately without a fade-out tail.
    var prefersImmediateDismiss: Bool {
        switch self {
        case .unlockSucceeded, .settingDisabled, .systemEdgeLightActive:
            return true
        case .sessionEndedOrTimedOut, .userStartedTypingPassword, .lowLightCleared:
            return false
        }
    }
}

/// Transition emitted whenever `LockScreenEdgeLightStateMachine` evaluates a new input.
nonisolated enum EdgeLightTransition: Equatable, Sendable {
    case unchanged
    case turnOn(strength: Double, width: Double, tint: Double, source: EdgeLightLightingSource, filteredLux: Double?)
    case updateIntensity(strength: Double, width: Double, tint: Double, source: EdgeLightLightingSource, filteredLux: Double?)
    case turnOff(reason: EdgeLightTurnOffReason, immediate: Bool)
}

// MARK: - Pure Deterministic State Machine

nonisolated struct LockScreenEdgeLightStateMachine: Equatable, Sendable {
    let alsEnterLux: Double
    let alsExitLux: Double
    let fallbackLuminanceEnter: Double
    let fallbackLuminanceExit: Double
    let emaFactor: Double
    let deadZone: Double
    let normalizedTint: Double

    private(set) var isSettingEnabled: Bool
    private(set) var isAuthSessionActive: Bool = false
    private(set) var isSystemEdgeLightActive: Bool = false
    private(set) var isUnlockSucceeded: Bool = false
    private(set) var isUserTypingPassword: Bool = false

    private(set) var isLowLightActive: Bool = false
    private(set) var lightingSource: EdgeLightLightingSource = .none
    private(set) var filteredLux: Double? = nil
    private(set) var filteredLuminance: Double? = nil

    private(set) var isLit: Bool = false
    private(set) var currentStrength: Double = 0.0
    private(set) var currentWidth: Double = 0.0
    private(set) var lastTurnOffReason: EdgeLightTurnOffReason? = nil

    init(
        isSettingEnabled: Bool = true,
        alsEnterLux: Double = LockScreenEdgeLightSpec.alsLowLightEnterLux,
        alsExitLux: Double = LockScreenEdgeLightSpec.alsLowLightExitLux,
        fallbackLuminanceEnter: Double = LockScreenEdgeLightSpec.fallbackDarkLuminanceEnter,
        fallbackLuminanceExit: Double = LockScreenEdgeLightSpec.fallbackDarkLuminanceExit,
        emaFactor: Double = LockScreenEdgeLightSpec.emaFactorPerFrame,
        deadZone: Double = LockScreenEdgeLightSpec.deadZoneFactorPerFrame,
        normalizedTint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint
    ) {
        self.isSettingEnabled = isSettingEnabled
        self.alsEnterLux = alsEnterLux
        self.alsExitLux = max(alsEnterLux, alsExitLux)
        self.fallbackLuminanceEnter = fallbackLuminanceEnter
        self.fallbackLuminanceExit = max(fallbackLuminanceEnter, fallbackLuminanceExit)
        self.emaFactor = min(1.0, max(0.01, emaFactor))
        self.deadZone = max(0.0, deadZone)
        self.normalizedTint = LockScreenEdgeLightSpec.clampedUnit(normalizedTint)
    }

    /// Resets per-lock-cycle latches while preserving the persistent user setting switch.
    @discardableResult
    mutating func resetForNewLockCycle() -> EdgeLightTransition {
        isAuthSessionActive = false
        isUnlockSucceeded = false
        isUserTypingPassword = false
        isLowLightActive = false
        lightingSource = .none
        filteredLux = nil
        filteredLuminance = nil
        return reconcile(preferredOffReason: .sessionEndedOrTimedOut)
    }

    /// Updates user setting toggle (`RecognizeMeSettings.edgeLightEnabled`).
    @discardableResult
    mutating func setSettingEnabled(_ enabled: Bool) -> EdgeLightTransition {
        isSettingEnabled = enabled
        return reconcile(preferredOffReason: enabled ? nil : .settingDisabled)
    }

    /// Updates whether a lock-screen face recognition session is currently running.
    @discardableResult
    mutating func setAuthSessionActive(_ active: Bool) -> EdgeLightTransition {
        isAuthSessionActive = active
        if active {
            isUnlockSucceeded = false
        }
        return reconcile(preferredOffReason: active ? nil : .sessionEndedOrTimedOut)
    }

    /// Updates system Edge Light active state (`AVCaptureDevice.isEdgeLightActive`).
    @discardableResult
    mutating func setSystemEdgeLightActive(_ active: Bool) -> EdgeLightTransition {
        isSystemEdgeLightActive = active
        return reconcile(preferredOffReason: active ? .systemEdgeLightActive : nil)
    }

    /// Marks unlock succeeded (immediately extinguishes and latches off until next lock cycle).
    @discardableResult
    mutating func markUnlockSucceeded() -> EdgeLightTransition {
        isUnlockSucceeded = true
        isAuthSessionActive = false
        return reconcile(preferredOffReason: .unlockSucceeded)
    }

    /// Marks that the user started typing a password in this lock cycle (latches off until next lock cycle).
    @discardableResult
    mutating func markUserStartedTypingPassword() -> EdgeLightTransition {
        isUserTypingPassword = true
        return reconcile(preferredOffReason: .userStartedTypingPassword)
    }

    /// Ingests a direct hardware ALS reading (`IOHIDAmbientLightSensorReader`).
    /// Applies RecognizeMe ALS branch dark hysteresis (`< 14 lx` enter, `>= 24 lx` exit)
    /// and Report 72 EMA (`0.2`) + deadzone (`0.2`) filtering for smooth strength mapping.
    @discardableResult
    mutating func ingestALSLux(_ rawLux: Double) -> EdgeLightTransition {
        guard rawLux.isFinite && rawLux >= 0.0 else {
            return .unchanged
        }
        lightingSource = .alsHID
        filteredLuminance = nil

        let updatedFiltered: Double
        if let prev = filteredLux {
            if abs(rawLux - prev) <= deadZone {
                updatedFiltered = prev
            } else {
                updatedFiltered = prev + emaFactor * (rawLux - prev)
            }
        } else {
            updatedFiltered = rawLux
        }
        filteredLux = updatedFiltered

        // Hysteresis uses direct instantaneous ALS reading for responsive low-light detection/exit
        // (matching `FeedbackArbiter`'s ALS branch semantics: `< 14 lx` enter, `>= 24 lx` exit).
        let wasLowLight = isLowLightActive
        if wasLowLight {
            isLowLightActive = (rawLux < alsExitLux)
        } else {
            isLowLightActive = (rawLux < alsEnterLux)
        }

        let offReason: EdgeLightTurnOffReason? = (wasLowLight && !isLowLightActive) ? .lowLightCleared : nil
        return reconcile(preferredOffReason: offReason)
    }

    /// Fallback lighting ingestion used strictly when hardware ALS is unavailable (`als_hid` returned `nil`).
    @discardableResult
    mutating func ingestFallbackMeanLuminance(_ meanLuminance: Double) -> EdgeLightTransition {
        guard meanLuminance.isFinite && meanLuminance >= 0.0 else {
            return .unchanged
        }
        lightingSource = .luminanceFallback
        filteredLux = nil

        let updatedFiltered: Double
        if let prev = filteredLuminance {
            if abs(meanLuminance - prev) <= deadZone {
                updatedFiltered = prev
            } else {
                updatedFiltered = prev + emaFactor * (meanLuminance - prev)
            }
        } else {
            updatedFiltered = meanLuminance
        }
        filteredLuminance = updatedFiltered

        let wasLowLight = isLowLightActive
        if wasLowLight {
            isLowLightActive = (meanLuminance < fallbackLuminanceExit)
        } else {
            isLowLightActive = (meanLuminance < fallbackLuminanceEnter)
        }

        let offReason: EdgeLightTurnOffReason? = (wasLowLight && !isLowLightActive) ? .lowLightCleared : nil
        return reconcile(preferredOffReason: offReason)
    }

    /// Evaluates the active blocking reason, if any, in deterministic priority order.
    func activeTurnOffReason() -> EdgeLightTurnOffReason? {
        if !isSettingEnabled { return .settingDisabled }
        if isUnlockSucceeded { return .unlockSucceeded }
        if isSystemEdgeLightActive { return .systemEdgeLightActive }
        if isUserTypingPassword { return .userStartedTypingPassword }
        if !isAuthSessionActive { return .sessionEndedOrTimedOut }
        if !isLowLightActive { return .lowLightCleared }
        return nil
    }

    // MARK: - Private Reconciliation

    private mutating func reconcile(preferredOffReason: EdgeLightTurnOffReason?) -> EdgeLightTransition {
        if let blockingReason = activeTurnOffReason() {
            let effectiveReason = preferredOffReason ?? blockingReason
            if isLit {
                isLit = false
                currentStrength = 0.0
                currentWidth = 0.0
                lastTurnOffReason = effectiveReason
                return .turnOff(
                    reason: effectiveReason,
                    immediate: effectiveReason.prefersImmediateDismiss
                )
            }
            return .unchanged
        }

        let nextStrength: Double
        switch lightingSource {
        case .alsHID:
            nextStrength = LockScreenEdgeLightSpec.effectStrength(
                forFilteredLux: filteredLux ?? alsEnterLux,
                isLowLightActive: true
            )
        case .luminanceFallback:
            nextStrength = LockScreenEdgeLightSpec.effectStrength(
                forFallbackMeanLuminance: filteredLuminance ?? fallbackLuminanceEnter,
                isLowLightActive: true
            )
        case .none:
            nextStrength = LockScreenEdgeLightSpec.minimumActiveStrength
        }
        let nextWidth = LockScreenEdgeLightSpec.normalizedWidth(forEffectStrength: nextStrength)

        if !isLit {
            isLit = true
            currentStrength = nextStrength
            currentWidth = nextWidth
            lastTurnOffReason = nil
            return .turnOn(
                strength: nextStrength,
                width: nextWidth,
                tint: normalizedTint,
                source: lightingSource,
                filteredLux: filteredLux
            )
        }

        // Suppress micro-jitter & ALS self-reflection staircase jumping while lit (`deadzone = 0.2`, row 20).
        if abs(nextStrength - currentStrength) >= LockScreenEdgeLightSpec.inLitStrengthUpdateDeadZone {
            currentStrength = nextStrength
            currentWidth = nextWidth
            return .updateIntensity(
                strength: nextStrength,
                width: nextWidth,
                tint: normalizedTint,
                source: lightingSource,
                filteredLux: filteredLux
            )
        }

        return .unchanged
    }
}

// MARK: - Privacy-Safe Password Typing Detector (Works Under EnableSecureEventInput)

/// Lightweight key-down age sample decoupled from `Agent/` so `LockScreen/` compiles standalone.
nonisolated struct LockScreenKeyDownTimingSample: Equatable, Sendable {
    let mediaTime: CFTimeInterval
    let secondsSinceKeyDown: CFTimeInterval
}

/// Detects when the user starts manually typing a password during an active lock-screen recognition
/// session without reading any key contents or requiring Input Monitoring permission.
nonisolated struct LockScreenPasswordTypingDetector: Equatable, Sendable {
    static let defaultJitterToleranceSeconds: TimeInterval = 0.04
    static let defaultPostIntentSecondKeyDownToleranceSeconds: TimeInterval = 0.08

    private let jitterToleranceSeconds: TimeInterval
    private let postIntentSecondKeyDownToleranceSeconds: TimeInterval
    private var isArmed: Bool = false
    private var baselineKeyDownEventTime: CFTimeInterval = -.infinity
    private var minimumKeyDownEventTime: CFTimeInterval = 0.0
    private var baselinePasswordCharCount: Int? = nil

    init(
        jitterToleranceSeconds: TimeInterval = LockScreenPasswordTypingDetector.defaultJitterToleranceSeconds,
        postIntentSecondKeyDownToleranceSeconds: TimeInterval = LockScreenPasswordTypingDetector.defaultPostIntentSecondKeyDownToleranceSeconds
    ) {
        self.jitterToleranceSeconds = max(0.0, jitterToleranceSeconds)
        self.postIntentSecondKeyDownToleranceSeconds = max(0.0, postIntentSecondKeyDownToleranceSeconds)
    }

    var armed: Bool { isArmed }

    mutating func reset() {
        isArmed = false
        baselineKeyDownEventTime = -.infinity
        minimumKeyDownEventTime = 0.0
        baselinePasswordCharCount = nil
    }

    /// Captures the HID baseline right as the authentication session starts.
    /// When `intentTriggerKeyDownAt` is non-nil (Trigger B opened the unlock gate via a single keypress),
    /// that single intent keypress is absorbed into the baseline so only a *subsequent* keypress counts as typing.
    mutating func arm(
        baseline: LockScreenKeyDownTimingSample,
        intentTriggerKeyDownAt: CFTimeInterval? = nil,
        initialPasswordCharCount: Int? = nil
    ) {
        isArmed = true
        let estimatedBaseline = Self.estimatedKeyDownTime(from: baseline)
        if let triggerAt = intentTriggerKeyDownAt {
            baselineKeyDownEventTime = max(estimatedBaseline, triggerAt)
            minimumKeyDownEventTime = max(
                baseline.mediaTime,
                triggerAt + postIntentSecondKeyDownToleranceSeconds
            )
        } else {
            baselineKeyDownEventTime = estimatedBaseline
            minimumKeyDownEventTime = baseline.mediaTime
        }
        baselinePasswordCharCount = initialPasswordCharCount
    }

    /// Returns `true` iff a new physical `.keyDown` occurred after arming or the focused
    /// secure text field's character count increased.
    func hasUserStartedTyping(
        sample: LockScreenKeyDownTimingSample,
        currentPasswordCharCount: Int? = nil
    ) -> Bool {
        guard isArmed else { return false }

        if let currentCount = currentPasswordCharCount {
            let baseCount = baselinePasswordCharCount ?? 0
            if currentCount > max(baseCount, 0) {
                return true
            }
        }

        let keyDownTime = Self.estimatedKeyDownTime(from: sample)
        guard keyDownTime.isFinite else { return false }
        guard keyDownTime >= minimumKeyDownEventTime else { return false }
        return keyDownTime > (baselineKeyDownEventTime + jitterToleranceSeconds)
    }

    private static func estimatedKeyDownTime(from sample: LockScreenKeyDownTimingSample) -> CFTimeInterval {
        let since = sample.secondsSinceKeyDown
        guard since.isFinite, since >= 0 else { return -.infinity }
        return sample.mediaTime - since
    }
}

// MARK: - Public Read-Only System Edge Light Active Sensor

/// Read-only abstraction over macOS's public `AVCaptureDevice.isEdgeLightActive` class property.
/// Never calls any private API or modifies Control Center state.
nonisolated protocol SystemEdgeLightActiveProviding: AnyObject, Sendable {
    var isSystemEdgeLightActive: Bool { get }
    /// Installs an optional change observer; returns an opaque cancellation closure.
    @MainActor
    func observeActiveChanges(_ handler: @escaping @MainActor @Sendable (Bool) -> Void) -> (@MainActor () -> Void)
}

nonisolated final class AVFoundationSystemEdgeLightActiveProvider: SystemEdgeLightActiveProviding, @unchecked Sendable {
    var isSystemEdgeLightActive: Bool {
        if #available(macOS 26.2, *) {
            return AVCaptureDevice.isEdgeLightActive
        }
        return false
    }

    @MainActor
    func observeActiveChanges(_ handler: @escaping @MainActor @Sendable (Bool) -> Void) -> (@MainActor () -> Void) {
        if #available(macOS 26.2, *) {
            let bridge = SystemEdgeLightKVOObserver(handler: handler)
            bridge.start()
            return { [bridge] in
                bridge.stop()
            }
        }
        return {}
    }
}

/// Bridges ObjC KVO on `+[AVCaptureDevice isEdgeLightActive]` (macOS 26.2+) onto `@MainActor`.
/// Thread-safe and `deinit`-guarded so dropping the cancellation closure never leaves a dangling KVO observer.
@available(macOS 26.2, *)
private nonisolated final class SystemEdgeLightKVOObserver: NSObject, @unchecked Sendable {
    nonisolated(unsafe) private static let kvoContext: UnsafeMutableRawPointer = {
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
        ptr.storeBytes(of: UInt8(0), as: UInt8.self)
        return ptr
    }()
    private let handler: @MainActor @Sendable (Bool) -> Void
    private let observingState = Mutex<Bool>(false)

    init(handler: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.handler = handler
        super.init()
    }

    deinit {
        stop()
    }

    func start() {
        let shouldAdd = observingState.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard shouldAdd else { return }
        (AVCaptureDevice.self as AnyObject).addObserver(
            self,
            forKeyPath: "edgeLightActive",
            options: [.new],
            context: Self.kvoContext
        )
    }

    func stop() {
        let shouldRemove = observingState.withLock { state -> Bool in
            guard state else { return false }
            state = false
            return true
        }
        guard shouldRemove else { return }
        (AVCaptureDevice.self as AnyObject).removeObserver(
            self,
            forKeyPath: "edgeLightActive",
            context: Self.kvoContext
        )
    }

    override func observeValue(
        forKeyPath keyPath: String?,
        of object: Any?,
        change: [NSKeyValueChangeKey: Any]?,
        context: UnsafeMutableRawPointer?
    ) {
        guard context == Self.kvoContext else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
            return
        }
        guard observingState.withLock({ $0 }) else { return }
        let active = AVCaptureDevice.isEdgeLightActive
        let cb = handler
        Task { @MainActor in
            cb(active)
        }
    }
}
