// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenUnlockGate.swift
//  RecognizeMe
//
//  Lock-screen unlock release gate preventing instant self-unlock after manual lock:
//    - Centralizes the post-lock observation policy (`absenceThresholdSeconds = 1.5 s`).
//    - Strictly discards any frames or events timestamped prior to the current lock moment.
//    - Releases unlock ONLY via:
//        A. Arrival after absence: continuous no-face >= `absenceThresholdSeconds`, followed by face presence.
//        B. Explicit user intent: any hardware key press or mouse click after the lock UI is presented.
//        C. Sleep / display / screensaver wake passthrough: wake action itself counts as explicit intent.
//    - Pure, deterministic state machine (`LockScreenUnlockGate`) + protocol-backed HID edge detector
//      (`LockScreenHIDIntentDetector`) + lightweight Vision face-presence detector (`VisionLockScreenFacePresenceDetector`).
//

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import QuartzCore
import Synchronization
import Vision

// MARK: - Centralized Unlock Gate Constants

nonisolated enum LockScreenUnlockGateDefaults {
    /// Continuous face-free duration required after manual lock before a returning face
    /// is allowed to trigger unlock (Trigger A: Arrival after absence).
    static let absenceThresholdSeconds: TimeInterval = 1.5

    /// Minimum Vision face-rectangle confidence treated as a present face during observation.
    static let observationMinFaceConfidence: Double = 0.50

    /// Brief post-lock settle window ignoring trailing lock-triggering input
    /// (e.g. `Ctrl+Cmd+Q` keyDown or Apple Menu -> Lock Screen click right at lock onset).
    static let postLockInputGraceSeconds: TimeInterval = 0.25

    /// Maximum age of a recent sleep/display wake event still classifying an incoming
    /// lock-screen transition as sleep-wake passthrough.
    static let sleepWakePassthroughWindowSeconds: TimeInterval = 1.0

    /// Polling cadence for HID key/click intent detection while the unlock gate is observing.
    static let inputPollIntervalSeconds: TimeInterval = 0.05

    /// Tolerance above baseline HID event timestamps to filter CoreGraphics/media-time clock jitter.
    static let inputTimestampJitterToleranceSeconds: TimeInterval = 0.04

    /// Tolerance when checking whether a second `.keyDown` occurred after a Trigger-B `.keyDown`
    /// (distinguishes a single unlock-intent keypress from manual password typing).
    static let postIntentSecondKeyDownToleranceSeconds: TimeInterval = 0.08
}

// MARK: - Unlock Gate Contracts & Pure State Machine

nonisolated enum LockScreenUnlockGateEntryMode: String, Equatable, Sendable {
    /// Manual lock (shortcut / Apple menu / hot corner / startup already locked): enters observation period.
    case strictObservation
    /// Wake from system/display sleep or dismissing screensaver into lock screen: immediate passthrough.
    case wakePassthrough
    /// User disabled "Delay unlock after locking screen" in System Settings: immediate passthrough.
    case gateDisabled
}

nonisolated enum LockScreenUserIntentInputKind: String, Equatable, Sendable {
    case keyDown
    case modifierKeyDown
    case leftMouseDown
    case rightMouseDown
    case otherMouseDown
    case pointerActivity

    /// Only `.keyDown` can possibly deposit a character into `loginwindow`'s focused `NSSecureTextField`.
    var mayHaveInsertedCharacterIntoPasswordField: Bool {
        self == .keyDown
    }
}

nonisolated enum LockScreenUnlockGateTrigger: Equatable, Sendable {
    /// Trigger A: Observed continuous post-lock absence >= threshold, then face appeared.
    case arrivalAfterAbsence(absenceDurationSeconds: TimeInterval)
    /// Trigger B: User pressed any key, clicked mouse, or intentionally interacted with trackpad/mouse.
    case userIntentInput(kind: LockScreenUserIntentInputKind, eventMediaTime: CFTimeInterval)
    /// Trigger ALS: Ambient Light Sensor detected human sit-down arrival in front of the device.
    case alsPresence(resumedAfterInterruptionSeconds: TimeInterval?)
    /// Sleep/display wake or screensaver dismissal into lock screen (wake action itself is explicit intent).
    case wakeFromSleep
    /// Delayed-unlock gate disabled by user in System Settings.
    case gateDisabled

    var telemetrySummary: String {
        switch self {
        case .arrivalAfterAbsence(let absenceSec):
            return String(format: "arrival_after_absence(absenceSec=%.2f)", absenceSec)
        case .userIntentInput(let kind, _):
            return "user_intent_input(kind=\(kind.rawValue))"
        case .alsPresence(let interruptedSec):
            if let sec = interruptedSec {
                return String(format: "als_presence(interruptedSec=%.2f)", sec)
            }
            return "als_presence"
        case .wakeFromSleep:
            return "wake_from_sleep"
        case .gateDisabled:
            return "gate_disabled_in_settings"
        }
    }
}

nonisolated enum LockScreenUnlockGateState: Equatable, Sendable {
    /// Not in an active lock cycle.
    case inactive
    /// Observing post-lock frames for continuous face-free duration >= threshold (or Trigger B input).
    case observingAbsence(absenceStartTime: TimeInterval?, continuousAbsenceSeconds: TimeInterval)
    /// Continuous face-free duration >= threshold observed; armed and waiting for face arrival (Trigger A) or input (Trigger B).
    case absenceSatisfied(observedAbsenceSeconds: TimeInterval, satisfiedAt: TimeInterval)
    /// Gate is open; normal recognition & Dual-Verdict unlock may proceed.
    case allowed(LockScreenUnlockGateTrigger)
}

nonisolated enum LockScreenUnlockGateTransition: Equatable, Sendable {
    case ignoredPreLockFrame
    case ignoredAlreadyAllowed
    case unchanged
    case absenceWindowSatisfied(observedAbsenceSeconds: TimeInterval)
    case opened(LockScreenUnlockGateTrigger)
}

/// Deterministic, side-effect-free state machine enforcing the lock-screen unlock release gate.
nonisolated struct LockScreenUnlockGate: Equatable, Sendable {
    let absenceThresholdSeconds: TimeInterval
    private(set) var lockTime: TimeInterval?
    private(set) var state: LockScreenUnlockGateState = .inactive

    init(absenceThresholdSeconds: TimeInterval = LockScreenUnlockGateDefaults.absenceThresholdSeconds) {
        self.absenceThresholdSeconds = max(0.0, absenceThresholdSeconds)
    }

    var isObserving: Bool {
        switch state {
        case .observingAbsence, .absenceSatisfied:
            return true
        case .inactive, .allowed:
            return false
        }
    }

    var isAbsenceSatisfied: Bool {
        if case .absenceSatisfied = state {
            return true
        }
        return false
    }

    var isAllowed: Bool {
        if case .allowed = state {
            return true
        }
        return false
    }

    var activeTrigger: LockScreenUnlockGateTrigger? {
        if case .allowed(let trigger) = state {
            return trigger
        }
        return nil
    }

    /// Non-nil strictly when Trigger B opened the gate via a regular `.keyDown` event.
    var intentTriggerKeyDownMediaTime: CFTimeInterval? {
        if case .allowed(.userIntentInput(let kind, let eventTime)) = state,
           kind.mayHaveInsertedCharacterIntoPasswordField {
            return eventTime
        }
        return nil
    }

    mutating func reset() {
        lockTime = nil
        state = .inactive
    }

    @discardableResult
    mutating func beginCycle(
        lockTime: TimeInterval,
        entryMode: LockScreenUnlockGateEntryMode
    ) -> LockScreenUnlockGateTransition {
        self.lockTime = lockTime
        switch entryMode {
        case .wakePassthrough:
            let trigger = LockScreenUnlockGateTrigger.wakeFromSleep
            state = .allowed(trigger)
            return .opened(trigger)
        case .gateDisabled:
            let trigger = LockScreenUnlockGateTrigger.gateDisabled
            state = .allowed(trigger)
            return .opened(trigger)
        case .strictObservation:
            state = .observingAbsence(absenceStartTime: nil, continuousAbsenceSeconds: 0.0)
            return .unchanged
        }
    }

    /// Evaluates one camera observation frame captured at monotonic `timestamp`.
    /// Frames captured prior to `lockTime` are strictly discarded (`.ignoredPreLockFrame`).
    @discardableResult
    mutating func ingestObservationFrame(
        facePresent: Bool,
        timestamp: TimeInterval
    ) -> LockScreenUnlockGateTransition {
        guard let lockTime else {
            return .unchanged
        }
        guard timestamp >= lockTime else {
            return .ignoredPreLockFrame
        }

        switch state {
        case .inactive:
            return .unchanged

        case .allowed:
            return .ignoredAlreadyAllowed

        case .observingAbsence(let absenceStart, _):
            if facePresent {
                state = .observingAbsence(absenceStartTime: nil, continuousAbsenceSeconds: 0.0)
                return .unchanged
            }

            if let start = absenceStart {
                guard timestamp >= start else {
                    return .unchanged
                }
                let elapsed = timestamp - start
                if elapsed >= absenceThresholdSeconds {
                    state = .absenceSatisfied(observedAbsenceSeconds: elapsed, satisfiedAt: timestamp)
                    return .absenceWindowSatisfied(observedAbsenceSeconds: elapsed)
                } else {
                    state = .observingAbsence(absenceStartTime: start, continuousAbsenceSeconds: elapsed)
                    return .unchanged
                }
            } else {
                if absenceThresholdSeconds <= 0.0 {
                    state = .absenceSatisfied(observedAbsenceSeconds: 0.0, satisfiedAt: timestamp)
                    return .absenceWindowSatisfied(observedAbsenceSeconds: 0.0)
                }
                state = .observingAbsence(absenceStartTime: timestamp, continuousAbsenceSeconds: 0.0)
                return .unchanged
            }

        case .absenceSatisfied(let observedAbsenceSeconds, _):
            guard facePresent else {
                return .unchanged
            }
            let trigger = LockScreenUnlockGateTrigger.arrivalAfterAbsence(
                absenceDurationSeconds: observedAbsenceSeconds
            )
            state = .allowed(trigger)
            return .opened(trigger)
        }
    }

    /// Records explicit user input (Trigger B: any key press or mouse click after lock UI presentation).
    @discardableResult
    mutating func recordUserIntentInput(
        kind: LockScreenUserIntentInputKind,
        eventMediaTime: CFTimeInterval
    ) -> LockScreenUnlockGateTransition {
        guard let lockTime, eventMediaTime >= lockTime else {
            return .unchanged
        }
        switch state {
        case .observingAbsence, .absenceSatisfied:
            let trigger = LockScreenUnlockGateTrigger.userIntentInput(
                kind: kind,
                eventMediaTime: eventMediaTime
            )
            state = .allowed(trigger)
            return .opened(trigger)
        case .allowed:
            return .ignoredAlreadyAllowed
        case .inactive:
            return .unchanged
        }
    }

    /// Promotes an active observation cycle to `.wakeFromSleep` if a display/system wake event
    /// arrives slightly after `com.apple.screenIsLocked`.
    @discardableResult
    mutating func promoteForWakeFromSleep() -> LockScreenUnlockGateTransition {
        switch state {
        case .observingAbsence, .absenceSatisfied:
            let trigger = LockScreenUnlockGateTrigger.wakeFromSleep
            state = .allowed(trigger)
            return .opened(trigger)
        case .allowed:
            return .ignoredAlreadyAllowed
        case .inactive:
            return .unchanged
        }
    }

    /// Refreshes trigger to `.wakeFromSleep` when waking from parked ALS standby so any prior
    /// parked `.keyDown` timestamp does not leak into `LockScreenPasswordInjector`.
    @discardableResult
    mutating func refreshForWakeFromSleep() -> LockScreenUnlockGateTransition {
        switch state {
        case .observingAbsence, .absenceSatisfied, .allowed:
            let trigger = LockScreenUnlockGateTrigger.wakeFromSleep
            state = .allowed(trigger)
            return .opened(trigger)
        case .inactive:
            return .unchanged
        }
    }

    /// Opens an active observation cycle immediately if the user disables the delayed-unlock setting.
    @discardableResult
    mutating func openBecauseDisabledInSettings() -> LockScreenUnlockGateTransition {
        switch state {
        case .observingAbsence, .absenceSatisfied:
            let trigger = LockScreenUnlockGateTrigger.gateDisabled
            state = .allowed(trigger)
            return .opened(trigger)
        case .allowed:
            return .ignoredAlreadyAllowed
        case .inactive:
            return .unchanged
        }
    }

    /// Opens an active observation cycle (or refreshes trigger to hands-free ALS wake after camera parking)
    /// when ALS confirms human sit-down arrival in front of the device.
    @discardableResult
    mutating func openForALSPresence(
        resumedAfterInterruptionSeconds: TimeInterval? = nil
    ) -> LockScreenUnlockGateTransition {
        let trigger = LockScreenUnlockGateTrigger.alsPresence(
            resumedAfterInterruptionSeconds: resumedAfterInterruptionSeconds
        )
        switch state {
        case .observingAbsence, .absenceSatisfied:
            state = .allowed(trigger)
            return .opened(trigger)
        case .allowed:
            // Refresh trigger so a prior parked keyDown timestamp does not leak into a hands-free ALS wake.
            state = .allowed(trigger)
            return .opened(trigger)
        case .inactive:
            return .unchanged
        }
    }

    /// Records a device-interaction wake from either post-lock observation or parked ALS standby.
    /// Ensures a `.keyDown` wake (e.g., pressing Spacebar after camera parked) always updates
    /// `intentTriggerKeyDownMediaTime` for `LockScreenPasswordInjector`'s single-character cleanup.
    @discardableResult
    mutating func recordWakeIntentInput(
        kind: LockScreenUserIntentInputKind,
        eventMediaTime: CFTimeInterval
    ) -> LockScreenUnlockGateTransition {
        guard let lockTime, eventMediaTime >= lockTime else {
            return .unchanged
        }
        switch state {
        case .observingAbsence, .absenceSatisfied, .allowed:
            let trigger = LockScreenUnlockGateTrigger.userIntentInput(
                kind: kind,
                eventMediaTime: eventMediaTime
            )
            state = .allowed(trigger)
            return .opened(trigger)
        case .inactive:
            return .unchanged
        }
    }
}

// MARK: - Privacy-Safe HID Key / Click Intent Detector (Works Under EnableSecureEventInput)

nonisolated struct LockScreenHIDInputSnapshot: Equatable, Sendable {
    let mediaTime: CFTimeInterval
    let secondsSinceKeyDown: CFTimeInterval
    let secondsSinceFlagsChanged: CFTimeInterval
    let secondsSinceLeftMouseDown: CFTimeInterval
    let secondsSinceRightMouseDown: CFTimeInterval
    let secondsSinceOtherMouseDown: CFTimeInterval
    let activeModifierFlags: CGEventFlags
    /// Minimum age across pointer motion, drag, and scroll wheel events (`.infinity` when omitted in legacy tests).
    let secondsSincePointerActivity: CFTimeInterval

    init(
        mediaTime: CFTimeInterval,
        secondsSinceKeyDown: CFTimeInterval,
        secondsSinceFlagsChanged: CFTimeInterval,
        secondsSinceLeftMouseDown: CFTimeInterval,
        secondsSinceRightMouseDown: CFTimeInterval,
        secondsSinceOtherMouseDown: CFTimeInterval,
        activeModifierFlags: CGEventFlags,
        secondsSincePointerActivity: CFTimeInterval = .infinity
    ) {
        self.mediaTime = mediaTime
        self.secondsSinceKeyDown = secondsSinceKeyDown
        self.secondsSinceFlagsChanged = secondsSinceFlagsChanged
        self.secondsSinceLeftMouseDown = secondsSinceLeftMouseDown
        self.secondsSinceRightMouseDown = secondsSinceRightMouseDown
        self.secondsSinceOtherMouseDown = secondsSinceOtherMouseDown
        self.activeModifierFlags = activeModifierFlags
        self.secondsSincePointerActivity = secondsSincePointerActivity
    }

    /// Minimum finite non-negative age across all interactive HID channels (keyboard, mouse buttons, trackpad/pointer).
    var minInteractionAgeSeconds: CFTimeInterval {
        let candidates = [
            secondsSinceKeyDown,
            secondsSinceFlagsChanged,
            secondsSinceLeftMouseDown,
            secondsSinceRightMouseDown,
            secondsSinceOtherMouseDown,
            secondsSincePointerActivity,
        ].filter { $0.isFinite && $0 >= 0.0 }
        return candidates.min() ?? .infinity
    }
}

nonisolated struct LockScreenDetectedIntentInput: Equatable, Sendable {
    let kind: LockScreenUserIntentInputKind
    let eventMediaTime: CFTimeInterval
}

nonisolated protocol LockScreenHIDInputReading: Sendable {
    func readSnapshot() -> LockScreenHIDInputSnapshot
}

/// Production macOS HID input age reader using `CGEventSource.secondsSinceLastEventType(.hidSystemState, ...)`.
/// Reads ZERO key contents, requires ZERO Input Monitoring permission, and remains functional on the
/// lock screen while `loginwindow` holds `EnableSecureEventInput()`.
nonisolated struct SystemLockScreenHIDInputReader: LockScreenHIDInputReading {
    func readSnapshot() -> LockScreenHIDInputSnapshot {
        // Query CoreGraphics HID timers BEFORE sampling `CACurrentMediaTime()` so first-call
        // WindowServer connection setup never skews `mediaTime - secondsSinceLastEventType`.
        let keyDown = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        let flagsChanged = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
        let leftMouse = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown)
        let rightMouse = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDown)
        let otherMouse = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .otherMouseDown)
        let mouseMoved = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
        let leftDragged = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDragged)
        let rightDragged = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .rightMouseDragged)
        let otherDragged = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .otherMouseDragged)
        let scrollWheel = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .scrollWheel)
        let flags = CGEventSource.flagsState(.hidSystemState)
        let now = CACurrentMediaTime()

        let pointerAges = [mouseMoved, leftDragged, rightDragged, otherDragged, scrollWheel]
            .filter { $0.isFinite && $0 >= 0.0 }
        let pointerAge = pointerAges.min() ?? .infinity

        return LockScreenHIDInputSnapshot(
            mediaTime: now,
            secondsSinceKeyDown: keyDown,
            secondsSinceFlagsChanged: flagsChanged,
            secondsSinceLeftMouseDown: leftMouse,
            secondsSinceRightMouseDown: rightMouse,
            secondsSinceOtherMouseDown: otherMouse,
            activeModifierFlags: flags,
            secondsSincePointerActivity: pointerAge
        )
    }
}

/// Edge-detecting HID intent monitor that distinguishes genuine post-lock key presses / mouse clicks
/// from trailing lock-triggering input (`Ctrl+Cmd+Q` key release, Apple Menu click, Hot Corner mouse motion,
/// and latched Caps Lock state).
nonisolated struct LockScreenHIDIntentDetector: Equatable, Sendable {
    /// Momentary modifier keys whose release after `Ctrl+Cmd+Q` must NOT falsely trigger unlock.
    static let momentaryModifierMask: CGEventFlags = [
        .maskCommand,
        .maskControl,
        .maskAlternate,
        .maskShift,
        .maskSecondaryFn,
    ]

    private let jitterToleranceSeconds: TimeInterval
    private let requiredPointerStillnessSeconds: TimeInterval
    private var isArmed: Bool = false
    private var minimumEventMediaTime: CFTimeInterval = 0
    private var baselineKeyDownEventTime: CFTimeInterval = -.infinity
    private var baselineFlagsChangedEventTime: CFTimeInterval = -.infinity
    private var baselineLeftMouseDownEventTime: CFTimeInterval = -.infinity
    private var baselineRightMouseDownEventTime: CFTimeInterval = -.infinity
    private var baselineOtherMouseDownEventTime: CFTimeInterval = -.infinity
    private var enablePointerWakeAfterStillness: Bool = false
    private var minimumPointerEventMediaTime: CFTimeInterval = 0
    private var baselinePointerActivityEventTime: CFTimeInterval = -.infinity
    private var isPointerWakeArmed: Bool = false
    private var lastMomentaryModifiers: CGEventFlags = []
    private var lastCapsLockEnabled: Bool = false
    private var awaitingInitialModifierRelease: Bool = false

    init(
        jitterToleranceSeconds: TimeInterval = LockScreenUnlockGateDefaults.inputTimestampJitterToleranceSeconds,
        requiredPointerStillnessSeconds: TimeInterval = 0.45
    ) {
        self.jitterToleranceSeconds = max(0.0, jitterToleranceSeconds)
        self.requiredPointerStillnessSeconds = max(0.0, requiredPointerStillnessSeconds)
    }

    var armed: Bool { isArmed }

    mutating func reset() {
        isArmed = false
        minimumEventMediaTime = 0
        baselineKeyDownEventTime = -.infinity
        baselineFlagsChangedEventTime = -.infinity
        baselineLeftMouseDownEventTime = -.infinity
        baselineRightMouseDownEventTime = -.infinity
        baselineOtherMouseDownEventTime = -.infinity
        enablePointerWakeAfterStillness = false
        minimumPointerEventMediaTime = 0
        baselinePointerActivityEventTime = -.infinity
        isPointerWakeArmed = false
        lastMomentaryModifiers = []
        lastCapsLockEnabled = false
        awaitingInitialModifierRelease = false
    }

    /// Captures the post-lock HID baseline. Events timestamped before `minimumEventMediaTime`
    /// or before the baseline event time (+ jitter tolerance) are ignored.
    /// When `enablePointerWakeAfterStillness` is `true`, trackpad/mouse movement & scroll also wake
    /// recognition strictly after `minimumPointerEventMediaTime` and observed pointer stillness.
    mutating func arm(
        baseline: LockScreenHIDInputSnapshot,
        minimumEventMediaTime: CFTimeInterval,
        enablePointerWakeAfterStillness: Bool = false,
        minimumPointerEventMediaTime: CFTimeInterval? = nil,
        pointerAlreadyStill: Bool = false
    ) {
        self.isArmed = true
        self.minimumEventMediaTime = max(baseline.mediaTime, minimumEventMediaTime)
        self.baselineKeyDownEventTime = Self.estimatedEventTime(
            mediaTime: baseline.mediaTime,
            secondsSince: baseline.secondsSinceKeyDown
        )
        self.baselineFlagsChangedEventTime = Self.estimatedEventTime(
            mediaTime: baseline.mediaTime,
            secondsSince: baseline.secondsSinceFlagsChanged
        )
        self.baselineLeftMouseDownEventTime = Self.estimatedEventTime(
            mediaTime: baseline.mediaTime,
            secondsSince: baseline.secondsSinceLeftMouseDown
        )
        self.baselineRightMouseDownEventTime = Self.estimatedEventTime(
            mediaTime: baseline.mediaTime,
            secondsSince: baseline.secondsSinceRightMouseDown
        )
        self.baselineOtherMouseDownEventTime = Self.estimatedEventTime(
            mediaTime: baseline.mediaTime,
            secondsSince: baseline.secondsSinceOtherMouseDown
        )
        self.enablePointerWakeAfterStillness = enablePointerWakeAfterStillness
        self.minimumPointerEventMediaTime = max(
            self.minimumEventMediaTime,
            minimumPointerEventMediaTime ?? self.minimumEventMediaTime
        )
        self.baselinePointerActivityEventTime = Self.estimatedEventTime(
            mediaTime: baseline.mediaTime,
            secondsSince: baseline.secondsSincePointerActivity
        )
        self.isPointerWakeArmed = enablePointerWakeAfterStillness && (
            pointerAlreadyStill
                || (baseline.mediaTime >= self.minimumPointerEventMediaTime
                    && baseline.secondsSincePointerActivity >= requiredPointerStillnessSeconds)
        )
        let momentary = baseline.activeModifierFlags.intersection(Self.momentaryModifierMask)
        self.lastMomentaryModifiers = momentary
        self.lastCapsLockEnabled = baseline.activeModifierFlags.contains(.maskAlphaShift)
        self.awaitingInitialModifierRelease = !momentary.isEmpty
    }

    /// Evaluates a fresh HID snapshot and returns the detected user intent input, if any.
    mutating func poll(snapshot: LockScreenHIDInputSnapshot) -> LockScreenDetectedIntentInput? {
        guard isArmed else { return nil }

        // 1. Regular keyDown (letters, Space, Return, arrows, function keys, etc.).
        if let keyDownTime = detectNewEvent(
            mediaTime: snapshot.mediaTime,
            secondsSince: snapshot.secondsSinceKeyDown,
            baselineEventTime: baselineKeyDownEventTime
        ) {
            return LockScreenDetectedIntentInput(kind: .keyDown, eventMediaTime: keyDownTime)
        }

        // 2. Mouse clicks (left / right / other; intentionally excludes passive `mouseMoved`).
        if let leftClickTime = detectNewEvent(
            mediaTime: snapshot.mediaTime,
            secondsSince: snapshot.secondsSinceLeftMouseDown,
            baselineEventTime: baselineLeftMouseDownEventTime
        ) {
            return LockScreenDetectedIntentInput(kind: .leftMouseDown, eventMediaTime: leftClickTime)
        }
        if let rightClickTime = detectNewEvent(
            mediaTime: snapshot.mediaTime,
            secondsSince: snapshot.secondsSinceRightMouseDown,
            baselineEventTime: baselineRightMouseDownEventTime
        ) {
            return LockScreenDetectedIntentInput(kind: .rightMouseDown, eventMediaTime: rightClickTime)
        }
        if let otherClickTime = detectNewEvent(
            mediaTime: snapshot.mediaTime,
            secondsSince: snapshot.secondsSinceOtherMouseDown,
            baselineEventTime: baselineOtherMouseDownEventTime
        ) {
            return LockScreenDetectedIntentInput(kind: .otherMouseDown, eventMediaTime: otherClickTime)
        }

        // 3. Modifier keys (`.flagsChanged`): ignore pure release edges from `Ctrl+Cmd+Q`,
        //    but detect any new modifier press, Caps Lock toggle, or fast modifier tap once released.
        let currentMomentary = snapshot.activeModifierFlags.intersection(Self.momentaryModifierMask)
        let currentCapsLock = snapshot.activeModifierFlags.contains(.maskAlphaShift)
        let flagsEventTime = Self.estimatedEventTime(
            mediaTime: snapshot.mediaTime,
            secondsSince: snapshot.secondsSinceFlagsChanged
        )

        let newlyPressedMomentary = !currentMomentary.subtracting(lastMomentaryModifiers).isEmpty
        let capsLockToggled = (currentCapsLock != lastCapsLockEnabled)
        let hasNewFlagsEvent = flagsEventTime.isFinite
            && flagsEventTime >= minimumEventMediaTime
            && flagsEventTime > (baselineFlagsChangedEventTime + jitterToleranceSeconds)

        if (newlyPressedMomentary || capsLockToggled) && snapshot.mediaTime >= minimumEventMediaTime {
            let resolvedTime = max(minimumEventMediaTime, flagsEventTime.isFinite ? flagsEventTime : snapshot.mediaTime)
            lastMomentaryModifiers = currentMomentary
            lastCapsLockEnabled = currentCapsLock
            return LockScreenDetectedIntentInput(kind: .modifierKeyDown, eventMediaTime: resolvedTime)
        }

        if awaitingInitialModifierRelease {
            // Pure modifier release from the lock shortcut (e.g. lifting Ctrl/Cmd after Ctrl+Cmd+Q).
            if flagsEventTime.isFinite && flagsEventTime > baselineFlagsChangedEventTime {
                baselineFlagsChangedEventTime = flagsEventTime
            }
            lastMomentaryModifiers = currentMomentary
            lastCapsLockEnabled = currentCapsLock
            if currentMomentary.isEmpty {
                awaitingInitialModifierRelease = false
            }
            return nil
        }

        // All initial modifiers were already released -> any new `.flagsChanged` event after
        // `minimumEventMediaTime` (including a sub-50ms Shift tap down+up between polls) is a real key press.
        if hasNewFlagsEvent {
            lastMomentaryModifiers = currentMomentary
            lastCapsLockEnabled = currentCapsLock
            return LockScreenDetectedIntentInput(kind: .modifierKeyDown, eventMediaTime: flagsEventTime)
        }

        lastMomentaryModifiers = currentMomentary
        lastCapsLockEnabled = currentCapsLock

        // 4. Optional settled trackpad/mouse movement & scroll wake (enabled strictly in ALS standby
        //    after post-lock grace + observed stillness, preventing Hot Corner deceleration false wakes).
        if enablePointerWakeAfterStillness {
            let pointerEventTime = Self.estimatedEventTime(
                mediaTime: snapshot.mediaTime,
                secondsSince: snapshot.secondsSincePointerActivity
            )
            if !isPointerWakeArmed {
                if pointerEventTime.isFinite && pointerEventTime > baselinePointerActivityEventTime {
                    baselinePointerActivityEventTime = pointerEventTime
                }
                if snapshot.mediaTime >= minimumPointerEventMediaTime
                    && snapshot.secondsSincePointerActivity >= requiredPointerStillnessSeconds {
                    isPointerWakeArmed = true
                }
            } else if pointerEventTime.isFinite
                && pointerEventTime >= minimumPointerEventMediaTime
                && pointerEventTime > (baselinePointerActivityEventTime + jitterToleranceSeconds) {
                baselinePointerActivityEventTime = pointerEventTime
                return LockScreenDetectedIntentInput(kind: .pointerActivity, eventMediaTime: pointerEventTime)
            }
        }

        return nil
    }

    private func detectNewEvent(
        mediaTime: CFTimeInterval,
        secondsSince: CFTimeInterval,
        baselineEventTime: CFTimeInterval
    ) -> CFTimeInterval? {
        let eventTime = Self.estimatedEventTime(mediaTime: mediaTime, secondsSince: secondsSince)
        guard eventTime.isFinite else { return nil }
        guard eventTime >= minimumEventMediaTime else { return nil }
        guard eventTime > (baselineEventTime + jitterToleranceSeconds) else { return nil }
        return eventTime
    }

    private static func estimatedEventTime(
        mediaTime: CFTimeInterval,
        secondsSince: CFTimeInterval
    ) -> CFTimeInterval {
        guard secondsSince.isFinite, secondsSince >= 0 else {
            return -.infinity
        }
        return mediaTime - secondsSince
    }
}

// MARK: - Hysteretic Face Proximity Tracker (Shared with Observation Presence Detector)

/// Schmitt-trigger hysteresis over normalized face span ratio (`max(bw, bh) / min(W, H)`).
/// Enters "present" at `enterMinSpanRatio` and only drops back to "absent" below `exitMinSpanRatio`
/// (`0.85 * enterMinSpanRatio`), preventing bounding-box jitter near the distance boundary from
/// falsely satisfying absence -> arrival self-unlock while still blocking distant passersby.
nonisolated struct FaceProximityHysteresis: Equatable, Sendable {
    var enterMinSpanRatio: Double
    var exitMinSpanRatio: Double
    private(set) var isPresent: Bool = false

    init(preset: UnlockDistancePreset = .normal) {
        self.enterMinSpanRatio = preset.minFaceSpanRatio
        self.exitMinSpanRatio = preset.absenceExitFaceSpanRatio
    }

    init(enterMinSpanRatio: Double, exitMinSpanRatio: Double) {
        let cleanEnter = (enterMinSpanRatio.isFinite && enterMinSpanRatio > 0.0) ? enterMinSpanRatio : 0.0
        let cleanExit = (exitMinSpanRatio.isFinite && exitMinSpanRatio > 0.0)
            ? min(cleanEnter, exitMinSpanRatio)
            : 0.0
        self.enterMinSpanRatio = cleanEnter
        self.exitMinSpanRatio = cleanExit
    }

    mutating func updateThresholds(preset: UnlockDistancePreset) {
        enterMinSpanRatio = preset.minFaceSpanRatio
        exitMinSpanRatio = preset.absenceExitFaceSpanRatio
    }

    mutating func reset() {
        isPresent = false
    }

    /// Evaluates the largest valid face's span ratio (`nil` if no confident face meets pixel floor)
    /// and returns the hysteretic presence state.
    @discardableResult
    mutating func evaluate(maxFaceSpanRatio: Double?) -> Bool {
        guard let span = maxFaceSpanRatio, span.isFinite, span > 0.0 else {
            isPresent = false
            return false
        }
        guard enterMinSpanRatio > 0.0 else {
            isPresent = true
            return true
        }
        let threshold = isPresent ? exitMinSpanRatio : enterMinSpanRatio
        isPresent = (span >= threshold)
        return isPresent
    }
}

// MARK: - Lightweight Observation-Period Face Presence Detector

nonisolated protocol LockScreenFacePresenceDetecting: Sendable {
    func detectFacePresent(in image: CGImage) -> Bool
    func detectFacePresent(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> Bool
    func warmUpIfNeeded()
    func updateUnlockDistancePreset(_ preset: UnlockDistancePreset)
    func resetPresenceTracking()
}

nonisolated extension LockScreenFacePresenceDetecting {
    func detectFacePresent(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> Bool {
        false
    }

    func warmUpIfNeeded() {}
    func updateUnlockDistancePreset(_ preset: UnlockDistancePreset) {}
    func resetPresenceTracking() {}
}

/// Fast, persistent Vision face-rectangle detector (`VNDetectFaceRectanglesRequestRevision3`)
/// used strictly during the lock-screen observation period without invoking ArcFace CoreML inference
/// or creating an `UnlockAdjudicator` operation. Applies the same proximity threshold as active
/// authentication with Schmitt-trigger hysteresis so distant passersby neither stall absence timing
/// nor prematurely open the unlock gate / illuminate Edge Light.
nonisolated final class VisionLockScreenFacePresenceDetector: LockScreenFacePresenceDetecting, Sendable {
    private struct DetectorState: @unchecked Sendable {
        let rectRequest: VNDetectFaceRectanglesRequest
        var hysteresis: FaceProximityHysteresis
    }

    private let minConfidence: Double
    private let minFacePixelDimension: Double
    private let state: Mutex<DetectorState>

    init(
        minConfidence: Double = LockScreenUnlockGateDefaults.observationMinFaceConfidence,
        unlockDistancePreset: UnlockDistancePreset = .normal,
        minFacePixelDimension: Double = FaceProximityGeometry.hardMinFacePixelDimension
    ) {
        self.minConfidence = minConfidence
        self.minFacePixelDimension = max(0.0, minFacePixelDimension)
        let req = VNDetectFaceRectanglesRequest()
        req.revision = VNDetectFaceRectanglesRequestRevision3
        self.state = Mutex(
            DetectorState(
                rectRequest: req,
                hysteresis: FaceProximityHysteresis(preset: unlockDistancePreset)
            )
        )
    }

    func updateUnlockDistancePreset(_ preset: UnlockDistancePreset) {
        state.withLock { $0.hysteresis.updateThresholds(preset: preset) }
    }

    func resetPresenceTracking() {
        state.withLock { $0.hysteresis.reset() }
    }

    /// Pre-warms Vision's face-rectangle neural network on a tiny offscreen buffer so the
    /// very first post-lock observation frame runs in ~15 ms instead of ~900 ms cold start.
    func warmUpIfNeeded() {
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let dummy = ctx.makeImage() else {
            return
        }
        state.withLock { s in
            let handler = VNImageRequestHandler(cgImage: dummy, orientation: .up, options: [:])
            _ = try? handler.perform([s.rectRequest])
        }
    }

    func detectFacePresent(in image: CGImage) -> Bool {
        state.withLock { s in
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            return performFacePresenceRequest(
                s.rectRequest,
                using: handler,
                imageWidth: image.width,
                imageHeight: image.height,
                hysteresis: &s.hysteresis
            )
        }
    }

    private struct PixelBufferRef: @unchecked Sendable {
        let buffer: CVPixelBuffer
    }

    func detectFacePresent(
        in pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .upMirrored
    ) -> Bool {
        // `withLock` runs synchronously and never retains `pixelBuffer` past return;
        // bridging through a local Sendable box keeps `req` disconnected from the caller's region.
        let bufferRef = PixelBufferRef(buffer: pixelBuffer)
        let rawW = CVPixelBufferGetWidth(pixelBuffer)
        let rawH = CVPixelBufferGetHeight(pixelBuffer)
        let (orientedW, orientedH): (Int, Int) = {
            switch orientation {
            case .left, .leftMirrored, .right, .rightMirrored:
                return (rawH, rawW)
            default:
                return (rawW, rawH)
            }
        }()
        return state.withLock { s in
            let handler = VNImageRequestHandler(
                cvPixelBuffer: bufferRef.buffer,
                orientation: orientation,
                options: [:]
            )
            return performFacePresenceRequest(
                s.rectRequest,
                using: handler,
                imageWidth: orientedW,
                imageHeight: orientedH,
                hysteresis: &s.hysteresis
            )
        }
    }

    private func performFacePresenceRequest(
        _ request: VNDetectFaceRectanglesRequest,
        using handler: VNImageRequestHandler,
        imageWidth: Int,
        imageHeight: Int,
        hysteresis: inout FaceProximityHysteresis
    ) -> Bool {
        do {
            try handler.perform([request])
        } catch {
            return hysteresis.evaluate(maxFaceSpanRatio: nil)
        }
        guard let observations = request.results, !observations.isEmpty else {
            return hysteresis.evaluate(maxFaceSpanRatio: nil)
        }
        var maxValidSpan: Double? = nil
        for obs in observations {
            guard Double(obs.confidence) >= minConfidence,
                  let metrics = FaceProximityGeometry.measure(
                      visionBoundingBox: obs.boundingBox,
                      imageWidth: imageWidth,
                      imageHeight: imageHeight
                  ),
                  FaceProximityGeometry.passesGate(
                      metrics,
                      minFaceSpanRatio: 0.0,
                      minPixelDimension: minFacePixelDimension
                  ) else {
                continue
            }
            if let existing = maxValidSpan {
                if metrics.spanRatio > existing { maxValidSpan = metrics.spanRatio }
            } else {
                maxValidSpan = metrics.spanRatio
            }
        }
        return hysteresis.evaluate(maxFaceSpanRatio: maxValidSpan)
    }
}
