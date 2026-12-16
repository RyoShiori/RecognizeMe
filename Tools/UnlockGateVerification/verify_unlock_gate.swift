// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_unlock_gate.swift
//  RecognizeMe — Standalone Verification Harness for Lock-Screen Instant-Unlock Fix
//
//  Verifies every requirement and edge case from `lockscreen-instant-unlock-fix-brief-2026-12-02.md`:
//    T1. Centralized 1.5 s absence threshold constant & configurability
//    T2. Sitting motionless for 65 s after manual lock -> NEVER unlocks (plus < 1.5 s dips reset)
//    T3. Leave >= 2.0 s and return -> Trigger A unlocks on arrival frame
//    T4. Nobody present at lock, person arrives later -> absence naturally satisfied, Trigger A unlocks
//    T5. Walk away after manual lock (including face sweep during stand-up) -> stays locked forever
//    T6. Pre-lock frames & pre-lock input strictly discarded
//    T7. Trigger B (keyDown, modifier tap/hold/CapsLock, left/right/other click) + anti-false-positive
//        immunity (Ctrl+Cmd+Q release, staggered modifier release, latched CapsLock, Apple Menu click,
//        Hot Corner passive mouse motion, clock jitter, post-lock grace window)
//    T8. Sleep/display wake passthrough + late-wake race promotion
//    T9. LockScreenPasswordInjector Trigger-B `.keyDown` compatibility (Spacebar/letter clears 1 stray char,
//        non-character key no-op, 2nd keyDown / multi-char manual typing still aborts fail-closed,
//        non-keyDown paths keep exact original behavior)
//    T10. VisionLockScreenFacePresenceDetector smoke test on blank frame
//

import AppKit
import AVFoundation
import CoreGraphics
import CoreML
import CryptoKit
import Darwin
import Foundation
import ImageIO
import QuartzCore
import Security
import Synchronization
import Vision

// MARK: - Minimal Test Mocks for Password Injector Verification

private actor MockUnlockAdjudicator: UnlockAdjudicating {
    private var outcomes: [UUID: OperationOutcome] = [:]

    func recordUnlocked(_ receipt: UnlockAuthorizationReceipt) {
        outcomes[receipt.operationID] = .unlocked(receipt: receipt, matcherAgreed: true)
    }

    func syncState() async -> AdjudicatorReadinessState { .ready(enrolledUserCount: 1) }
    func counters() async -> AdjudicatorCounters { AdjudicatorCounters() }
    func enrolledUserIDs() async -> [UUID] { [] }
    func storeEscrowedSecret(_ secretData: Data, label: String) async throws {}
    func clearEscrowedSecret() async -> Bool { true }
    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole
    ) async throws -> UUID { userID }
    func removeEnrolledTemplate(userID: UUID) async -> Bool { true }
    func beginAuthenticationOperation(operationID: UUID) async throws {}
    func submitProbeFrame(_ frame: AdjudicationProbeFrame) async throws -> AdjudicationFrameResponse {
        AdjudicationFrameResponse(
            operationID: frame.operationID,
            matchedUserID: nil,
            discreteConfidence: .unknown,
            rawQualityScore: 0,
            framesEvaluated: 0,
            quorumFramesRequired: 3,
            quorumReached: false
        )
    }
    func finalizeOperation(
        operationID: UUID,
        antiSpoofingVerified: Bool,
        spoofSuspected: Bool
    ) async -> Result<OperationOutcome, OutcomeUnavailable> {
        if let existing = outcomes[operationID] { return .success(existing) }
        return .failure(.notRecorded)
    }
    func lookUpOutcome(operationID: UUID) async -> Result<OperationOutcome, OutcomeUnavailable> {
        if let existing = outcomes[operationID] { return .success(existing) }
        return .failure(.notRecorded)
    }
    func cancelOperation(operationID: UUID) async {}
    func resetLockoutAfterPasscodeAuth() async -> Bool { true }
    func recordVerdictDisagreement() async {}
    func commitTemplateEvolutionUpdate(
        operationID: UUID,
        receipt: UnlockAuthorizationReceipt,
        dualVerdictAgreed: Bool,
        discreteConfidence: UserIdentityConfidence,
        antiSpoofingVerified: Bool
    ) async -> TemplateEvolutionCommitOutcome {
        .skipped(reason: "mock")
    }
    func templateEvolutionStatuses() async -> [TemplateEvolutionStatus] { [] }
    func resetDynamicObservations(userID: UUID) async throws -> TemplateEvolutionStatus {
        throw EscrowVaultError.secretNotConfigured
    }
}

private nonisolated final class MockPasswordFocusChecker: PasswordFocusChecking, @unchecked Sendable {
    var trusted = true
    var locked = true
    var lockUIShowing = true
    var heldModifiers: CGEventFlags = []
    var recentHardwareKeyDownSinceLockUI = false
    var hardwareKeyDownAfterIntent = false
    /// `nil` simulates real `NSSecureTextField` (does not expose `kAXNumberOfCharactersAttribute`).
    var exposedCharCount: Int? = nil
    var simulatedBufferProvider: (@Sendable () -> Int)? = nil

    func permitsLockScreenControl() -> Bool { trusted }
    func isSessionLocked() -> Bool { locked }
    func isLockUIShowing() -> Bool { lockUIShowing }
    func activeInteractiveModifierFlags() -> CGEventFlags { heldModifiers }
    func hasRecentHardwareKeyDown(since referenceMediaTime: CFTimeInterval) -> Bool { recentHardwareKeyDownSinceLockUI }
    func hasHardwareKeyDownAfter(_ eventMediaTime: CFTimeInterval, toleranceSeconds: CFTimeInterval) -> Bool {
        hardwareKeyDownAfterIntent
    }

    func verifyPasswordFieldFocus(requireEmptyField: Bool) -> PasswordFocusCheckResult {
        verifyPasswordFieldFocus(requireEmptyField: requireEmptyField, maxAllowedExistingCharacters: 0)
    }

    func verifyPasswordFieldFocus(
        requireEmptyField: Bool,
        maxAllowedExistingCharacters: Int
    ) -> PasswordFocusCheckResult {
        guard trusted else { return .notFocused(.accessibilityNotTrusted) }
        guard locked else { return .notFocused(.sessionNotLocked) }
        if requireEmptyField, let count = focusedFieldCharacterCount(), count > max(0, maxAllowedExistingCharacters) {
            return .notFocused(.userAlreadyTyping)
        }
        return .focusedSecureField(ownerPID: 42)
    }

    func focusedFieldCharacterCount() -> Int? {
        if let provider = simulatedBufferProvider, exposedCharCount != nil {
            return provider()
        }
        return exposedCharCount
    }
}

private nonisolated final class RecordingKeystrokePoster: KeystrokeEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [String] = []
    private var events: [String] = []
    private var submittedText: String? = nil

    init(initialFieldText: String = "") {
        self.buffer = initialFieldText.map { String($0) }
    }

    var currentBufferText: String {
        lock.withLock { buffer.joined() }
    }

    var currentBufferCount: Int {
        lock.withLock { buffer.count }
    }

    var recordedEvents: [String] {
        lock.withLock { events }
    }

    var submittedPassword: String? {
        lock.withLock { submittedText }
    }

    func postUnicodeCharacter(_ utf16Units: [UniChar]) -> Bool {
        let str = String(utf16CodeUnits: utf16Units, count: utf16Units.count)
        lock.withLock {
            buffer.append(str)
            events.append("CHAR:\(str)")
        }
        return true
    }

    func postDeleteKey() -> Bool {
        lock.withLock {
            if !buffer.isEmpty {
                buffer.removeLast()
            }
            events.append("DELETE")
        }
        return true
    }

    func postReturnKey() -> Bool {
        lock.withLock {
            submittedText = buffer.joined()
            events.append("RETURN")
        }
        return true
    }
}

// MARK: - Verification Runner

private struct UnlockGateVerificationRunner {
    private var passCount = 0
    private var failures: [String] = []

    private mutating func check(_ name: String, _ condition: Bool, _ detail: String = "") {
        if condition {
            passCount += 1
            print("  [PASS] \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        } else {
            let msg = "[FAIL] \(name)\(detail.isEmpty ? "" : " — \(detail)")"
            failures.append(msg)
            print("  \(msg)")
        }
    }

    mutating func runAll() async -> Int32 {
        print("=== RecognizeMe Lock-Screen Unlock Gate Verification ===")

        // -------------------------------------------------------------------------
        // T1: Centralized 1.5 s absence constant & configurability
        // -------------------------------------------------------------------------
        do {
            let defaultGate = LockScreenUnlockGate()
            let customGate = LockScreenUnlockGate(absenceThresholdSeconds: 2.25)
            check(
                "T1 Centralized 1.5 s Absence Threshold Constant",
                LockScreenUnlockGateDefaults.absenceThresholdSeconds == 1.5
                    && defaultGate.absenceThresholdSeconds == 1.5
                    && customGate.absenceThresholdSeconds == 2.25,
                "default=\(LockScreenUnlockGateDefaults.absenceThresholdSeconds)s custom=\(customGate.absenceThresholdSeconds)s"
            )
        }

        // -------------------------------------------------------------------------
        // T2: Sitting motionless for 65 s after manual lock -> NEVER unlocks
        // -------------------------------------------------------------------------
        do {
            var gate = LockScreenUnlockGate()
            let lockT: TimeInterval = 100.0
            let initTrans = gate.beginCycle(lockTime: lockT, entryMode: .strictObservation)
            var everOpened = false
            for i in 1...650 {
                let t = lockT + Double(i) * 0.1
                let tr = gate.ingestObservationFrame(facePresent: true, timestamp: t)
                if case .opened = tr { everOpened = true }
            }
            // Brief 1.40 s dip (< 1.50 s) followed by face return must reset absence and NOT unlock.
            for i in 0...14 {
                let t = lockT + 66.0 + Double(i) * 0.1 // 0.0 ... 1.4 s
                let tr = gate.ingestObservationFrame(facePresent: false, timestamp: t)
                if case .opened = tr { everOpened = true }
                if case .absenceWindowSatisfied = tr { everOpened = true }
            }
            let returnAfterShortDip = gate.ingestObservationFrame(facePresent: true, timestamp: lockT + 67.5)
            if case .opened = returnAfterShortDip { everOpened = true }

            check(
                "T2 Sitting Motionless 65 s + 1.4 s Dip -> Never Auto-Unlocks",
                initTrans == .unchanged
                    && !everOpened
                    && gate.state == .observingAbsence(absenceStartTime: nil, continuousAbsenceSeconds: 0.0)
                    && !gate.isAllowed,
                "state=\(gate.state)"
            )
        }

        // -------------------------------------------------------------------------
        // T3: Leave >= 2.0 s and return -> Trigger A unlocks on arrival frame
        // -------------------------------------------------------------------------
        do {
            var gate = LockScreenUnlockGate()
            let lockT: TimeInterval = 100.0
            gate.beginCycle(lockTime: lockT, entryMode: .strictObservation)

            // Sit for 2 s
            for i in 1...20 {
                _ = gate.ingestObservationFrame(facePresent: true, timestamp: lockT + Double(i) * 0.1)
            }
            // Leave at t = 102.1; stay absent until 104.1 (2.0 s)
            var satisfiedAt: TimeInterval? = nil
            var prematurelyOpened = false
            for i in 0...20 {
                let t = 102.1 + Double(i) * 0.1
                let tr = gate.ingestObservationFrame(facePresent: false, timestamp: t)
                switch tr {
                case .absenceWindowSatisfied:
                    satisfiedAt = t
                case .opened:
                    prematurelyOpened = true
                default:
                    break
                }
            }
            let stillLockedBeforeReturn = !gate.isAllowed && gate.isAbsenceSatisfied

            // Return at t = 104.2
            let arrivalTransition = gate.ingestObservationFrame(facePresent: true, timestamp: 104.2)
            let openedByArrival: Bool
            if case .opened(.arrivalAfterAbsence(let dur)) = arrivalTransition {
                openedByArrival = dur >= 1.5 - 1e-9
            } else {
                openedByArrival = false
            }

            check(
                "T3 Leave >= 2.0 s Then Return -> Trigger A Opens Gate on Arrival",
                satisfiedAt != nil
                    && abs((satisfiedAt ?? 0) - 103.6) < 1e-6
                    && !prematurelyOpened
                    && stillLockedBeforeReturn
                    && openedByArrival
                    && gate.isAllowed,
                "satisfiedAt=\(satisfiedAt.map { String(format: "%.2f", $0) } ?? "nil") transition=\(arrivalTransition)"
            )
        }

        // -------------------------------------------------------------------------
        // T4: Nobody present at lock, person arrives later -> A directly satisfied
        // -------------------------------------------------------------------------
        do {
            var gate = LockScreenUnlockGate()
            let lockT: TimeInterval = 200.0
            gate.beginCycle(lockTime: lockT, entryMode: .strictObservation)

            var satisfied = false
            for i in 0...15 {
                let t = 200.2 + Double(i) * 0.1
                if case .absenceWindowSatisfied = gate.ingestObservationFrame(facePresent: false, timestamp: t) {
                    satisfied = true
                }
            }
            let arrival = gate.ingestObservationFrame(facePresent: true, timestamp: 210.0)
            let ok: Bool
            if case .opened(.arrivalAfterAbsence) = arrival { ok = true } else { ok = false }

            check(
                "T4 Empty Desk at Lock -> Person Arrives Later -> Trigger A Opens Immediately",
                satisfied && ok && gate.isAllowed,
                "satisfied=\(satisfied) arrival=\(arrival)"
            )
        }

        // -------------------------------------------------------------------------
        // T5: Walk away after manual lock (with face sweep during stand-up) -> stays locked
        // -------------------------------------------------------------------------
        do {
            var gate = LockScreenUnlockGate()
            let lockT: TimeInterval = 300.0
            gate.beginCycle(lockTime: lockT, entryMode: .strictObservation)

            var anyOpen = false
            // Sit 0.4 s
            for i in 1...4 {
                if case .opened = gate.ingestObservationFrame(facePresent: true, timestamp: lockT + Double(i) * 0.1) {
                    anyOpen = true
                }
            }
            // Brief 0.7 s gap while standing up, then face sweeps back across camera
            for i in 5...12 {
                if case .opened = gate.ingestObservationFrame(facePresent: false, timestamp: lockT + Double(i) * 0.1) {
                    anyOpen = true
                }
            }
            if case .opened = gate.ingestObservationFrame(facePresent: true, timestamp: lockT + 1.3) {
                anyOpen = true
            }
            // Now walk away completely for 20 s with nobody returning
            var absenceSatisfiedCount = 0
            for i in 14...214 {
                let tr = gate.ingestObservationFrame(facePresent: false, timestamp: lockT + Double(i) * 0.1)
                if case .opened = tr { anyOpen = true }
                if case .absenceWindowSatisfied = tr { absenceSatisfiedCount += 1 }
            }

            check(
                "T5 Walk Away (+ Stand-Up Face Sweep) -> Stays Locked Indefinitely",
                !anyOpen && absenceSatisfiedCount == 1 && gate.isAbsenceSatisfied && !gate.isAllowed,
                "anyOpen=\(anyOpen) absenceSatisfiedCount=\(absenceSatisfiedCount) state=\(gate.state)"
            )
        }

        // -------------------------------------------------------------------------
        // T6: Pre-lock frames & pre-lock input strictly discarded
        // -------------------------------------------------------------------------
        do {
            var gate = LockScreenUnlockGate()
            let lockT: TimeInterval = 500.0
            gate.beginCycle(lockTime: lockT, entryMode: .strictObservation)

            var allPreLockIgnored = true
            for i in 0..<50 {
                let t = 495.0 + Double(i) * 0.1 // 495.0 ... 499.9 < 500.0
                let tr = gate.ingestObservationFrame(facePresent: false, timestamp: t)
                if tr != .ignoredPreLockFrame {
                    allPreLockIgnored = false
                }
            }
            let preLockInput = gate.recordUserIntentInput(kind: .keyDown, eventMediaTime: 499.95)
            let postLockFace = gate.ingestObservationFrame(facePresent: true, timestamp: 500.1)

            check(
                "T6 Pre-Lock Frames & Pre-Lock Input Strictly Discarded",
                allPreLockIgnored
                    && preLockInput == .unchanged
                    && postLockFace == .unchanged
                    && !gate.isAllowed
                    && !gate.isAbsenceSatisfied,
                "allPreLockIgnored=\(allPreLockIgnored) state=\(gate.state)"
            )
        }

        // -------------------------------------------------------------------------
        // T7: HID Intent Detector (All 5 Trigger-B Inputs + All Anti-False-Positive Guards)
        // -------------------------------------------------------------------------
        do {
            func makeSnap(
                t: CFTimeInterval,
                keyDownAt: CFTimeInterval = 0,
                flagsAt: CFTimeInterval = 0,
                leftAt: CFTimeInterval = 0,
                rightAt: CFTimeInterval = 0,
                otherAt: CFTimeInterval = 0,
                flags: CGEventFlags = []
            ) -> LockScreenHIDInputSnapshot {
                LockScreenHIDInputSnapshot(
                    mediaTime: t,
                    secondsSinceKeyDown: max(0, t - keyDownAt),
                    secondsSinceFlagsChanged: max(0, t - flagsAt),
                    secondsSinceLeftMouseDown: max(0, t - leftAt),
                    secondsSinceRightMouseDown: max(0, t - rightAt),
                    secondsSinceOtherMouseDown: max(0, t - otherAt),
                    activeModifierFlags: flags
                )
            }

            // 7a: Ctrl+Cmd+Q lock with Ctrl+Cmd held past arming, staggered release, jitter, then fast Shift tap
            var det = LockScreenHIDIntentDetector()
            det.arm(
                baseline: makeSnap(
                    t: 100.20,
                    keyDownAt: 99.98,
                    flagsAt: 99.95,
                    leftAt: 80.0,
                    flags: [.maskControl, .maskCommand]
                ),
                minimumEventMediaTime: 100.33
            )
            // Poll during grace with jitter (+30 ms) and still holding Ctrl+Cmd
            let p1 = det.poll(snapshot: makeSnap(t: 100.25, keyDownAt: 100.01, flagsAt: 99.98, leftAt: 80.02, flags: [.maskControl, .maskCommand]))
            // Release Ctrl at 100.40 (still holding Cmd)
            let p2 = det.poll(snapshot: makeSnap(t: 100.42, keyDownAt: 99.98, flagsAt: 100.40, leftAt: 80.0, flags: [.maskCommand]))
            // Release Cmd at 100.48 -> all modifiers released!
            let p3 = det.poll(snapshot: makeSnap(t: 100.50, keyDownAt: 99.98, flagsAt: 100.48, leftAt: 80.0, flags: []))
            // Idle poll at 100.55 with no new events
            let p4 = det.poll(snapshot: makeSnap(t: 100.55, keyDownAt: 99.98, flagsAt: 100.48, leftAt: 80.0, flags: []))
            // Fast 15 ms Shift tap (down at 102.00, up at 102.015, polled at 102.03 with flags=[])
            let p5 = det.poll(snapshot: makeSnap(t: 102.03, keyDownAt: 99.98, flagsAt: 102.015, leftAt: 80.0, flags: []))

            check(
                "T7a Ctrl+Cmd+Q Staggered Release Ignored + Subsequent Fast Shift Tap Detected",
                p1 == nil && p2 == nil && p3 == nil && p4 == nil && p5?.kind == .modifierKeyDown,
                "p1..p4=nil p5=\(String(describing: p5))"
            )

            // 7b: Latched Caps Lock ON at lock -> ignored, does NOT block Shift tap, AND toggling Caps Lock triggers!
            var detCaps = LockScreenHIDIntentDetector()
            detCaps.arm(
                baseline: makeSnap(t: 200.20, keyDownAt: 199.98, flagsAt: 199.95, flags: [.maskAlphaShift]),
                minimumEventMediaTime: 200.33
            )
            let c1 = detCaps.poll(snapshot: makeSnap(t: 201.00, keyDownAt: 199.98, flagsAt: 199.95, flags: [.maskAlphaShift]))
            let c2 = detCaps.poll(snapshot: makeSnap(t: 202.00, keyDownAt: 199.98, flagsAt: 201.98, flags: [.maskAlphaShift])) // fast Shift tap while CapsLock latched!
            var detCapsToggle = LockScreenHIDIntentDetector()
            detCapsToggle.arm(
                baseline: makeSnap(t: 200.20, keyDownAt: 199.98, flagsAt: 199.95, flags: [.maskAlphaShift]),
                minimumEventMediaTime: 200.33
            )
            let c3 = detCapsToggle.poll(snapshot: makeSnap(t: 202.00, keyDownAt: 199.98, flagsAt: 201.98, flags: [])) // toggled CapsLock OFF

            check(
                "T7b Latched CapsLock Does Not False-Trigger or Block Shift/CapsLock Intent",
                c1 == nil && c2?.kind == .modifierKeyDown && c3?.kind == .modifierKeyDown,
                "c1=\(String(describing: c1)) c2=\(String(describing: c2?.kind)) c3=\(String(describing: c3?.kind))"
            )

            // 7c: Apple Menu click before lock ignored; post-lock keyDown, left/right/other clicks all trigger
            var detKey = LockScreenHIDIntentDetector()
            detKey.arm(baseline: makeSnap(t: 300.20, keyDownAt: 290.0, leftAt: 299.95), minimumEventMediaTime: 300.33)
            let mIdle = detKey.poll(snapshot: makeSnap(t: 301.00, keyDownAt: 290.0, leftAt: 299.95))
            let kHit = detKey.poll(snapshot: makeSnap(t: 301.50, keyDownAt: 301.48, leftAt: 299.95))

            var detLeft = LockScreenHIDIntentDetector()
            detLeft.arm(baseline: makeSnap(t: 300.20, leftAt: 299.95), minimumEventMediaTime: 300.33)
            let lHit = detLeft.poll(snapshot: makeSnap(t: 301.50, leftAt: 301.47))

            var detRight = LockScreenHIDIntentDetector()
            detRight.arm(baseline: makeSnap(t: 300.20, rightAt: 250.0), minimumEventMediaTime: 300.33)
            let rHit = detRight.poll(snapshot: makeSnap(t: 301.50, rightAt: 301.49))

            var detOther = LockScreenHIDIntentDetector()
            detOther.arm(baseline: makeSnap(t: 300.20, otherAt: 10.0), minimumEventMediaTime: 300.33)
            let oHit = detOther.poll(snapshot: makeSnap(t: 301.50, otherAt: 301.46))

            // Input inside post-lock grace window (< 300.33) must be ignored
            var detGrace = LockScreenHIDIntentDetector()
            detGrace.arm(baseline: makeSnap(t: 300.20, keyDownAt: 299.95), minimumEventMediaTime: 300.33)
            let gIgnored = detGrace.poll(snapshot: makeSnap(t: 300.30, keyDownAt: 300.28))

            check(
                "T7c Apple Menu Click Ignored + Grace Enforced + KeyDown/Left/Right/Other Click Detected",
                mIdle == nil
                    && gIgnored == nil
                    && kHit?.kind == .keyDown
                    && lHit?.kind == .leftMouseDown
                    && rHit?.kind == .rightMouseDown
                    && oHit?.kind == .otherMouseDown,
                "k=\(String(describing: kHit?.kind)) l=\(String(describing: lHit?.kind)) r=\(String(describing: rHit?.kind)) o=\(String(describing: oHit?.kind))"
            )

            // 7d: Feeding Trigger B into LockScreenUnlockGate opens immediately even while sitting motionless!
            var gate = LockScreenUnlockGate()
            gate.beginCycle(lockTime: 300.0, entryMode: .strictObservation)
            _ = gate.ingestObservationFrame(facePresent: true, timestamp: 300.5)
            let openedByKey = gate.recordUserIntentInput(kind: .keyDown, eventMediaTime: 301.48)
            check(
                "T7d Trigger B Opens Gate Immediately Without Waiting for Absence",
                openedByKey == .opened(.userIntentInput(kind: .keyDown, eventMediaTime: 301.48))
                    && gate.isAllowed
                    && gate.intentTriggerKeyDownMediaTime == 301.48,
                "openedByKey=\(openedByKey)"
            )
        }

        // -------------------------------------------------------------------------
        // T8: Sleep-Wake Passthrough & Late-Wake Promotion
        // -------------------------------------------------------------------------
        do {
            var wakeGate = LockScreenUnlockGate()
            let tWake = wakeGate.beginCycle(lockTime: 400.0, entryMode: .wakePassthrough)

            var racedGate = LockScreenUnlockGate()
            racedGate.beginCycle(lockTime: 400.0, entryMode: .strictObservation)
            let tPromoted = racedGate.promoteForWakeFromSleep()

            check(
                "T8 Sleep-Wake Passthrough & Late-Wake Promotion Open Gate Immediately",
                tWake == .opened(.wakeFromSleep)
                    && wakeGate.isAllowed
                    && wakeGate.intentTriggerKeyDownMediaTime == nil
                    && tPromoted == .opened(.wakeFromSleep)
                    && racedGate.isAllowed,
                "tWake=\(tWake) tPromoted=\(tPromoted)"
            )
        }

        // -------------------------------------------------------------------------
        // T9: LockScreenPasswordInjector Trigger-B `.keyDown` Integration Tests
        // -------------------------------------------------------------------------
        do {
            let escrowBackend = InMemoryKeychainBackend()
            let testVault = EscrowSecretVault(
                service: "ryo.RecognizeMe.test.unlockGate.\(UUID().uuidString)",
                account: "ephemeral.test.escrow",
                keychainBackend: escrowBackend
            )
            let secretString = "P@ssw0rd!9"
            try? testVault.storeSecret(Data(secretString.utf8), label: "RecognizeMe Ephemeral Test")
            defer { try? testVault.clearSecret() }

            guard testVault.hasSecret() else {
                check("T9 Ephemeral Keychain Setup", false, "Could not store ephemeral test secret in Keychain")
                return 1
            }

            func makeAuthorizedReceipt(adjudicator: MockUnlockAdjudicator) async -> UnlockAuthorizationReceipt {
                let receipt = UnlockAuthorizationReceipt(
                    receiptID: UUID(),
                    operationID: UUID(),
                    userID: UUID(),
                    issuedAt: Date(),
                    escrowKeyTag: testVault.escrowKeyTag
                )
                await adjudicator.recordUnlocked(receipt)
                return receipt
            }

            let adj = MockUnlockAdjudicator()
            let now = CACurrentMediaTime()

            // The unscoped AX bit may be true in every restricted case. Check the same
            // policy used by the live preflight, including a grant revoked before input.
            let controlCases: [(Bool?, Bool, Bool?, Bool, LockScreenControlAccess.Scope)] = [
                (true, true, nil, true, .allApplications),
                (true, true, nil, false, .allApplications),
                (false, true, false, true, .limitedApplications),
                (false, true, true, true, .limitedApplications),
                (false, false, false, false, .noCurrentAccess),
                (nil, true, nil, true, .undetermined),
            ]
            for (all, trusted, target, post, expectedScope) in controlCases {
                let access = LockScreenControlAccess(
                    scope: .init(allApplicationsTrusted: all, anyApplicationTrusted: trusted || target == true),
                    accessibilityTrusted: trusted, lockScreenTargetTrusted: target, postEventAccess: post
                )
                let focus = MockPasswordFocusChecker()
                let poster = RecordingKeystrokePoster()
                let injector = LockScreenPasswordInjector(escrowVault: testVault, focusChecker: focus, eventPoster: poster)
                focus.lockUIShowing = false
                focus.trusted = access.permitsLockScreenControl
                let preflight = injector.preflightFocusCheck(allowPendingLockUI: true)
                let shouldAllow = all == true && post
                var correct = access.scope == expectedScope && preflight.isReadyForInjection == shouldAllow
                if !shouldAllow {
                    let receipt = await makeAuthorizedReceipt(adjudicator: adj)
                    let reads = escrowBackend.totalReadOps
                    let result = await injector.redeemAndInject(receipt: receipt, adjudicator: adj)
                    correct = correct && result == .aborted(.accessibilityNotTrusted)
                        && escrowBackend.totalReadOps == reads && poster.recordedEvents.isEmpty
                }
                check("T36 lock-screen control preflight \(expectedScope.rawValue) target=\(String(describing: target)) post=\(post)", correct)
            }

            // T9a: Trigger B via Spacebar (1 stray space in hidden-count NSSecureTextField) -> clears space & injects exact password!
            do {
                let focus = MockPasswordFocusChecker()
                focus.recentHardwareKeyDownSinceLockUI = true // Spacebar occurred after lockUIShownAt!
                focus.hardwareKeyDownAfterIntent = false      // No 2nd key pressed!
                focus.exposedCharCount = nil                  // Real macOS NSSecureTextField hides count
                let poster = RecordingKeystrokePoster(initialFieldText: " ")
                let injector = LockScreenPasswordInjector(
                    escrowVault: testVault,
                    focusChecker: focus,
                    eventPoster: poster,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0,
                    revealPasswordFieldBeforeTyping: true,
                    revealFieldSettleMilliseconds: 0,
                    postDeleteSettleMilliseconds: 0
                )
                let receipt = await makeAuthorizedReceipt(adjudicator: adj)
                let outcome = await injector.redeemAndInject(
                    receipt: receipt,
                    adjudicator: adj,
                    lockUIShownAt: now - 5.0,
                    intentTriggerKeyDownAt: now - 0.3
                )
                let injectedOK: Bool
                if case .injected = outcome { injectedOK = true } else { injectedOK = false }
                let deleteCount = poster.recordedEvents.filter { $0 == "DELETE" }.count
                check(
                    "T9a Trigger-B Spacebar (Stray ' ' in Box) -> Cleared & Exact Password Submitted",
                    injectedOK && poster.submittedPassword == secretString && deleteCount == 2,
                    "outcome=\(outcome) match=\(poster.submittedPassword == secretString) deletes=\(deleteCount)"
                )
            }

            // T9b: Trigger B via non-character keyDown (e.g. Arrow key -> box empty, count=nil) -> extra delete is harmless no-op!
            do {
                let focus = MockPasswordFocusChecker()
                focus.recentHardwareKeyDownSinceLockUI = true
                focus.hardwareKeyDownAfterIntent = false
                focus.exposedCharCount = nil
                let poster = RecordingKeystrokePoster(initialFieldText: "")
                let injector = LockScreenPasswordInjector(
                    escrowVault: testVault,
                    focusChecker: focus,
                    eventPoster: poster,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0,
                    revealPasswordFieldBeforeTyping: true,
                    revealFieldSettleMilliseconds: 0,
                    postDeleteSettleMilliseconds: 0
                )
                let receipt = await makeAuthorizedReceipt(adjudicator: adj)
                let outcome = await injector.redeemAndInject(
                    receipt: receipt,
                    adjudicator: adj,
                    lockUIShownAt: now - 5.0,
                    intentTriggerKeyDownAt: now - 0.3
                )
                let injectedOK: Bool
                if case .injected = outcome { injectedOK = true } else { injectedOK = false }
                check(
                    "T9b Trigger-B Non-Character KeyDown (Empty Box) -> Exact Password Submitted",
                    injectedOK && poster.submittedPassword == secretString,
                    "outcome=\(outcome) match=\(poster.submittedPassword == secretString)"
                )
            }

            // T9c: Trigger B via Spacebar when AX exposes charCount=1 -> preflight + inject succeed & exactDelta=true
            do {
                let poster = RecordingKeystrokePoster(initialFieldText: " ")
                let focus = MockPasswordFocusChecker()
                focus.recentHardwareKeyDownSinceLockUI = true
                focus.hardwareKeyDownAfterIntent = false
                focus.exposedCharCount = 1
                focus.simulatedBufferProvider = { poster.currentBufferCount }
                let injector = LockScreenPasswordInjector(
                    escrowVault: testVault,
                    focusChecker: focus,
                    eventPoster: poster,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0,
                    revealPasswordFieldBeforeTyping: true,
                    revealFieldSettleMilliseconds: 0,
                    postDeleteSettleMilliseconds: 0
                )
                let preflight = injector.preflightFocusCheck(allowPendingLockUI: true, maxAllowedExistingCharacters: 1)
                let receipt = await makeAuthorizedReceipt(adjudicator: adj)
                let outcome = await injector.redeemAndInject(
                    receipt: receipt,
                    adjudicator: adj,
                    lockUIShownAt: now - 5.0,
                    intentTriggerKeyDownAt: now - 0.3
                )
                let exactDeltaOK: Bool
                if case .injected(let diag) = outcome {
                    exactDeltaOK = (diag.fieldAcceptedInput == true && diag.fieldMatchedExpectedDelta == true)
                } else {
                    exactDeltaOK = false
                }
                check(
                    "T9c Trigger-B Exposed AX charCount=1 -> Preflight & Exact-Delta Injection Succeed",
                    preflight.isReadyForInjection && exactDeltaOK && poster.submittedPassword == secretString,
                    "preflight=\(preflight) exactDeltaOK=\(exactDeltaOK)"
                )
            }

            // T9d: Trigger B `.keyDown` followed by a 2nd `.keyDown` (user manually typing password!) -> MUST abort fail-closed!
            do {
                let focus = MockPasswordFocusChecker()
                focus.recentHardwareKeyDownSinceLockUI = true
                focus.hardwareKeyDownAfterIntent = true // User kept typing!
                let poster = RecordingKeystrokePoster(initialFieldText: "my")
                let injector = LockScreenPasswordInjector(
                    escrowVault: testVault,
                    focusChecker: focus,
                    eventPoster: poster,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0,
                    revealPasswordFieldBeforeTyping: true,
                    revealFieldSettleMilliseconds: 0,
                    postDeleteSettleMilliseconds: 0
                )
                let receipt = await makeAuthorizedReceipt(adjudicator: adj)
                let outcome = await injector.redeemAndInject(
                    receipt: receipt,
                    adjudicator: adj,
                    lockUIShownAt: now - 5.0,
                    intentTriggerKeyDownAt: now - 0.3
                )
                check(
                    "T9d Second Hardware KeyDown After Trigger B -> Fail-Closed Abort (.userAlreadyTyping, 0 Events)",
                    outcome == .aborted(.userAlreadyTyping)
                        && poster.recordedEvents.isEmpty
                        && poster.currentBufferText == "my",
                    "outcome=\(outcome) events=\(poster.recordedEvents.count)"
                )
            }

            // T9e: Normal Trigger A / Wake / Modifier / Click (`intentTriggerKeyDownAt == nil`) keeps exact original behavior
            do {
                let focus = MockPasswordFocusChecker()
                focus.recentHardwareKeyDownSinceLockUI = false
                let poster = RecordingKeystrokePoster(initialFieldText: "")
                let injector = LockScreenPasswordInjector(
                    escrowVault: testVault,
                    focusChecker: focus,
                    eventPoster: poster,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0,
                    revealPasswordFieldBeforeTyping: true,
                    revealFieldSettleMilliseconds: 0,
                    postDeleteSettleMilliseconds: 0
                )
                let receipt = await makeAuthorizedReceipt(adjudicator: adj)
                let outcome = await injector.redeemAndInject(
                    receipt: receipt,
                    adjudicator: adj,
                    lockUIShownAt: now - 5.0,
                    intentTriggerKeyDownAt: nil
                )
                let deleteCount = poster.recordedEvents.filter { $0 == "DELETE" }.count

                // And if a user types manually during Trigger A (`intentTriggerKeyDownAt == nil`), still aborts!
                focus.recentHardwareKeyDownSinceLockUI = true
                let poster2 = RecordingKeystrokePoster(initialFieldText: "p")
                let injector2 = LockScreenPasswordInjector(
                    escrowVault: testVault,
                    focusChecker: focus,
                    eventPoster: poster2,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0
                )
                let receipt2 = await makeAuthorizedReceipt(adjudicator: adj)
                let outcome2 = await injector2.redeemAndInject(
                    receipt: receipt2,
                    adjudicator: adj,
                    lockUIShownAt: now - 5.0,
                    intentTriggerKeyDownAt: nil
                )

                let ok1: Bool
                if case .injected = outcome { ok1 = true } else { ok1 = false }
                check(
                    "T9e Non-KeyDown Path Unchanged (Exact 1 Reveal Delete + Manual-Typing Guard Intact)",
                    ok1
                        && poster.submittedPassword == secretString
                        && deleteCount == 1
                        && outcome2 == .aborted(.userAlreadyTyping)
                        && poster2.recordedEvents.isEmpty,
                    "deleteCount=\(deleteCount) manualGuardOutcome=\(outcome2)"
                )
            }
        }

        // -------------------------------------------------------------------------
        // T10: SystemPasswordFocusChecker.hasHardwareKeyDownAfter Real Math Check
        // -------------------------------------------------------------------------
        do {
            let tIntent = CACurrentMediaTime() - 0.50
            // Case 1: Only the Trigger-B keyDown occurred at tIntent (~0.50 s ago) -> must return false!
            let checkerSingleKey = SystemPasswordFocusChecker(
                requireLockedSession: false,
                secondsSinceHardwareKeyDownProvider: { 0.50 }
            )
            // Case 2: A 2nd keyDown occurred 0.05 s ago (~0.45 s AFTER tIntent) -> must return true!
            let checkerSecondKey = SystemPasswordFocusChecker(
                requireLockedSession: false,
                secondsSinceHardwareKeyDownProvider: { 0.05 }
            )
            let singleKeyFlagged = checkerSingleKey.hasHardwareKeyDownAfter(
                tIntent,
                toleranceSeconds: LockScreenUnlockGateDefaults.postIntentSecondKeyDownToleranceSeconds
            )
            let secondKeyFlagged = checkerSecondKey.hasHardwareKeyDownAfter(
                tIntent,
                toleranceSeconds: LockScreenUnlockGateDefaults.postIntentSecondKeyDownToleranceSeconds
            )
            check(
                "T10 SystemPasswordFocusChecker.hasHardwareKeyDownAfter Distinguishes 1st vs 2nd Key",
                !singleKeyFlagged && secondKeyFlagged,
                "singleKeyFlagged=\(singleKeyFlagged) secondKeyFlagged=\(secondKeyFlagged)"
            )
        }

        // -------------------------------------------------------------------------
        // T11: VisionLockScreenFacePresenceDetector Warm-Up, Blank Frame & Optional Real Face
        // -------------------------------------------------------------------------
        do {
            let cs = CGColorSpaceCreateDeviceRGB()
            var blankImage: CGImage? = nil
            if let ctx = CGContext(
                data: nil,
                width: 320,
                height: 240,
                bitsPerComponent: 8,
                bytesPerRow: 320 * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.setFillColor(CGColor(red: 0.45, green: 0.45, blue: 0.45, alpha: 1.0))
                ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
                blankImage = ctx.makeImage()
            }
            let detector = VisionLockScreenFacePresenceDetector()
            detector.warmUpIfNeeded()
            let t0 = CACurrentMediaTime()
            let detectedOnBlank = blankImage.map { detector.detectFacePresent(in: $0) } ?? true
            let warmLatencyMs = (CACurrentMediaTime() - t0) * 1000.0
            let maxWarmLatencyMs = (ProcessInfo.processInfo.environment["CI"] == "true") ? 1000.0 : 150.0
            check(
                "T11a VisionLockScreenFacePresenceDetector Warmed Blank Frame -> False & Fast",
                blankImage != nil && !detectedOnBlank && warmLatencyMs < maxWarmLatencyMs,
                String(format: "detectedOnBlank=%@ warmLatencyMs=%.2f limitMs=%.0f", "\(detectedOnBlank)", warmLatencyMs, maxWarmLatencyMs)
            )

            if let facePath = CommandLine.arguments.dropFirst().first,
               let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: facePath) as CFURL, nil),
               let faceImg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                let t1 = CACurrentMediaTime()
                let detectedOnFace = detector.detectFacePresent(in: faceImg)
                let faceLatencyMs = (CACurrentMediaTime() - t1) * 1000.0
                check(
                    "T11b VisionLockScreenFacePresenceDetector Real Face Image -> True & Fast",
                    detectedOnFace && faceLatencyMs < 150.0,
                    String(format: "detectedOnFace=%@ latencyMs=%.2f", "\(detectedOnFace)", faceLatencyMs)
                )
            }
        }

        // -------------------------------------------------------------------------
        // T12: `delayUnlockAfterLock` Setting Backwards-Compatible Decode & Gate Disabled Mode
        // -------------------------------------------------------------------------
        do {
            // Legacy v1.0.0 settings.json lacking `delayUnlockAfterLock` must default it to `true`
            // while preserving all other user-configured values.
            let legacyJSON = """
            {
              "schemaVersion": 1,
              "agentEnabled": true,
              "maxFailedAttempts": 8,
              "templateEvolutionEnabled": false,
              "templateEvolutionDriftFloor": 0.9,
              "idleTimeoutSeconds": 300,
              "updatedAtISO8601": "2026-12-01T00:00:00Z"
            }
            """
            let legacyDecoded = try? JSONDecoder().decode(RecognizeMeSettings.self, from: Data(legacyJSON.utf8))
            var disabledSettings = RecognizeMeSettings()
            disabledSettings.delayUnlockAfterLock = false
            let roundTripped = (try? JSONEncoder().encode(disabledSettings))
                .flatMap { try? JSONDecoder().decode(RecognizeMeSettings.self, from: $0) }

            var disabledGate = LockScreenUnlockGate()
            let tDisabled = disabledGate.beginCycle(lockTime: 600.0, entryMode: .gateDisabled)

            var liveToggleGate = LockScreenUnlockGate()
            liveToggleGate.beginCycle(lockTime: 600.0, entryMode: .strictObservation)
            let tLiveOpened = liveToggleGate.openBecauseDisabledInSettings()

            check(
                "T12 Settings Toggle Backwards-Compatible Decode + Gate Disabled Mode",
                legacyDecoded?.delayUnlockAfterLock == true
                    && legacyDecoded?.maxFailedAttempts == 8
                    && legacyDecoded?.templateEvolutionEnabled == false
                    && legacyDecoded?.idleTimeoutSeconds == 300
                    && roundTripped?.delayUnlockAfterLock == false
                    && tDisabled == .opened(.gateDisabled)
                    && disabledGate.isAllowed
                    && tLiveOpened == .opened(.gateDisabled)
                    && liveToggleGate.isAllowed,
                "legacyDefault=\(String(describing: legacyDecoded?.delayUnlockAfterLock)) roundTrip=\(String(describing: roundTripped?.delayUnlockAfterLock))"
            )
        }

        // -------------------------------------------------------------------------
        // T13: Security Hardening (Release Env Override Blocked + Keychain Store CRUD)
        // -------------------------------------------------------------------------
        do {
            let tmpRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("recognizeme-sec-verify-\(UUID().uuidString)", isDirectory: true)
            let fakeCA = tmpRoot.appendingPathComponent("evil_injected.ca", isDirectory: true)
            try? FileManager.default.createDirectory(at: fakeCA, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpRoot) }

            setenv("RECOGNIZEME_CA_DIR", tmpRoot.path, 1)
            defer { unsetenv("RECOGNIZEME_CA_DIR") }
            let injectedURL = LockScreenAssetLocator.url(forCA: "evil_injected")

            let kcStore = RecognizeMeKeychainItemStore(
                service: "ryo.RecognizeMe.test.kc.\(UUID().uuidString)",
                account: "sec04.roundtrip"
            )
            defer { _ = kcStore.delete() }
            let s1 = kcStore.upsert(Data("alpha".utf8), label: "RecognizeMe Test")
            let existsBefore = kcStore.exists()
            let s2 = kcStore.upsert(Data("beta".utf8), label: "RecognizeMe Test")
            let loaded = kcStore.load().data.flatMap { String(data: $0, encoding: .utf8) }
            let sDel = kcStore.delete()
            let existsAfter = kcStore.exists()

            check(
                "T13 Release Blocks RECOGNIZEME_CA_DIR + Keychain Store Roundtrip",
                injectedURL == nil
                    && s1 == errSecSuccess
                    && existsBefore
                    && s2 == errSecSuccess
                    && loaded == "beta"
                    && sDel == errSecSuccess
                    && !existsAfter,
                "injectedURL=\(String(describing: injectedURL)) loaded=\(loaded ?? "nil") existsAfter=\(existsAfter)"
            )
        }

        do {
            for side in [2, 3, 7] {
                let pixels = (0..<(side * side)).map { UInt8(truncatingIfNeeded: $0 * 71) }
                for dtype in [MLMultiArrayDataType.float32, .float16, .double, .int32] {
                    for (row, col) in [(side, 1), (side + 3, 1), (1, side + 1)] {
                        var storage = [UInt64](repeating: 0, count: side * (row + col))
                        let exact = try storage.withUnsafeMutableBytes { bytes in
                            let array = try MLMultiArray(dataPointer: bytes.baseAddress!, shape: [1, 1, NSNumber(value: side), NSNumber(value: side)],
                                                         dataType: dtype, strides: [1, 1, NSNumber(value: row), NSNumber(value: col)], deallocator: nil)
                            try CoreMLMultiArrayBuffer.fillGrayscaleInputArray(array, pixels: pixels, sideLength: side)
                            let indexed = pixels.indices.map {
                                array[[0, 0, NSNumber(value: $0 / side), NSNumber(value: $0 % side)]].floatValue
                            }
                            return indexed == pixels.map(Float.init) && CoreMLMultiArrayBuffer.readFloatArray(array) == indexed
                        }
                        check("Tensor \(side)x\(side) type=\(dtype.rawValue) strides=\(row),\(col)", exact)
                    }
                }
            }
        } catch {
            check("Tensor layout fixtures", false, String(describing: error))
        }

        // -------------------------------------------------------------------------
        // T14: BUG-01 / BUG-03 / BUG-04 Regression Suite
        // -------------------------------------------------------------------------
        do {
            // BUG-03: PID reuse check rejects root/launchd (PID 1) and unrelated same-UID binaries.
            let pid1Rejected = !LockScreenSpaceManager.isRecognizeMeOwnerProcess(1)
            let unrelatedSelfRejected = !LockScreenSpaceManager.isRecognizeMeOwnerProcess(getpid())

            // BUG-04: Strided (non-contiguous) MLMultiArray readFloatArray accuracy.
            var stridedOK = false
            var rawBacking = [Float](repeating: -999.0, count: 16)
            // Shape [2, 3] with row stride 8 -> row 0 at [0,1,2], row 1 at [8,9,10].
            rawBacking[0] = 1.25; rawBacking[1] = -2.5; rawBacking[2] = 3.75
            rawBacking[8] = 4.0;  rawBacking[9] = 5.5;  rawBacking[10] = -6.25
            rawBacking.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress else { return }
                if let arr = try? MLMultiArray(
                    dataPointer: base,
                    shape: [2, 3],
                    dataType: .float32,
                    strides: [8, 1],
                    deallocator: nil
                ) {
                    let extracted = CoreMLMultiArrayBuffer.readFloatArray(arr)
                    stridedOK = (extracted == [1.25, -2.5, 3.75, 4.0, 5.5, -6.25])
                }
            }

            // BUG-01: Low rawQualityScore (< 0.25) blocks unlock WITHOUT resetting consecutiveFailures.
            let vaultTmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("recognizeme-bug01-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: vaultTmp) }
            let tVault = TemplateVault(
                vaultDirectoryURL: vaultTmp,
                keychainService: "ryo.RecognizeMe.test.vault",
                keyStore: InMemoryTestKeyStore()
            )
            let eVault = EscrowSecretVault(
                service: "ryo.RecognizeMe.test.bug01.\(UUID().uuidString)",
                account: "escrow",
                keychainBackend: InMemoryKeychainBackend()
            )
            try? eVault.storeSecret(Data("secret".utf8), label: "Test")
            defer { try? eVault.clearSecret() }

            let lutURL = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/Models/calibration_lut.json")
            let cal = ProbabilityCalibrator.loadFromBundle(fileURL: lutURL)
            let realAdj = UnlockAdjudicator(
                templateVault: tVault,
                escrowVault: eVault,
                calibrator: cal,
                maxConsecutiveFailures: 3,
                persistLockoutState: false,
                reauthPolicy: .disabled
            )
            var enrolledVec = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
            enrolledVec[0] = 1.0
            var imposterVec = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
            imposterVec[1] = 1.0

            let uid = UUID()
            _ = try? await realAdj.registerEnrolledTemplate(
                userID: uid,
                samples: [
                    EnrollmentFeatureSample(
                        direction: .center,
                        embedding: enrolledVec,
                        rawQualityScore: 0.9,
                        captureQuality: 0.9,
                        detectionConfidence: 0.98
                    )
                ],
                providerID: "test",
                usedFewerAngles: true,
                faceRole: .primary
            )

            // 1st attempt: imposter -> consecutiveFailures becomes 1 (totalNoMatch = 1).
            let opImp = UUID()
            try? await realAdj.beginAuthenticationOperation(operationID: opImp)
            for i in 0..<3 {
                _ = try? await realAdj.submitProbeFrame(AdjudicationProbeFrame(
                    operationID: opImp, frameIndex: i, timestamp: Double(i) * 0.1,
                    embedding: imposterVec, rawQualityScore: 0.9, poseDirection: .center, antiSpoofingFramePassed: true
                ))
            }
            _ = await realAdj.finalizeOperation(operationID: opImp, antiSpoofingVerified: true)

            // 2nd attempt: matching vector (`certain`), but low quality (`0.10 < 0.25`) -> must block as `.lowAssurance`
            // without resetting `consecutiveFailures` or incrementing `totalUnlocked`!
            let opLowQ = UUID()
            try? await realAdj.beginAuthenticationOperation(operationID: opLowQ)
            for i in 0..<3 {
                _ = try? await realAdj.submitProbeFrame(AdjudicationProbeFrame(
                    operationID: opLowQ, frameIndex: i, timestamp: Double(i) * 0.1,
                    embedding: enrolledVec, rawQualityScore: 0.10, poseDirection: .center, antiSpoofingFramePassed: true
                ))
            }
            let lowQRes = await realAdj.finalizeOperation(operationID: opLowQ, antiSpoofingVerified: true)
            let countersAfterLowQ = await realAdj.counters()

            // Two more imposters should now hit `maxConsecutiveFailures == 3` (proving `consecutiveFailures == 1` was preserved!).
            for _ in 0..<2 {
                let opNext = UUID()
                try? await realAdj.beginAuthenticationOperation(operationID: opNext)
                for i in 0..<3 {
                    _ = try? await realAdj.submitProbeFrame(AdjudicationProbeFrame(
                        operationID: opNext, frameIndex: i, timestamp: Double(i) * 0.1,
                        embedding: imposterVec, rawQualityScore: 0.9, poseDirection: .center, antiSpoofingFramePassed: true
                    ))
                }
                _ = await realAdj.finalizeOperation(operationID: opNext, antiSpoofingVerified: true)
            }
            let stateAfter3Failures = await realAdj.syncState()
            let lowQBlocked: Bool
            if case .success(.unlockBlocked(reason: .lowAssurance)) = lowQRes {
                lowQBlocked = true
            } else {
                lowQBlocked = false
            }

            check(
                "T14 BUG-01/03/04 Regressions (Quality Parity + PID-Reuse Guard + Strided MLMultiArray)",
                pid1Rejected
                    && unrelatedSelfRejected
                    && stridedOK
                    && lowQBlocked
                    && countersAfterLowQ.totalUnlocked == 0
                    && stateAfter3Failures == AdjudicatorReadinessState.lockedOut(reason: .consecutiveFailures),
                "pid1Rejected=\(pid1Rejected) selfRejected=\(unrelatedSelfRejected) stridedOK=\(stridedOK) lowQBlocked=\(lowQBlocked) state=\(stateAfter3Failures)"
            )

            // T15: Spoof/PAD rejection counts toward `maxConsecutiveFailures` so continuous retry + carousel
            // runs until the configured failure limit before engaging `.spoofSuspected` lockout.
            await realAdj.resetLockoutAfterPasscodeAuth()
            var spoofChanges: [LockoutStateChange] = []
            var readyAfterAttempt1 = false
            var readyAfterAttempt2 = false
            for attempt in 1...3 {
                let opSpoof = UUID()
                try? await realAdj.beginAuthenticationOperation(operationID: opSpoof)
                for i in 0..<3 {
                    _ = try? await realAdj.submitProbeFrame(AdjudicationProbeFrame(
                        operationID: opSpoof, frameIndex: i, timestamp: Double(i) * 0.1,
                        embedding: enrolledVec, rawQualityScore: 0.9, poseDirection: .center, antiSpoofingFramePassed: true
                    ))
                }
                let spoofRes = await realAdj.finalizeOperation(
                    operationID: opSpoof,
                    antiSpoofingVerified: false,
                    spoofSuspected: true
                )
                if case .success(.spoofSuspected(let ch)) = spoofRes {
                    spoofChanges.append(ch)
                }
                let st = await realAdj.syncState()
                if attempt == 1, case .ready = st { readyAfterAttempt1 = true }
                if attempt == 2, case .ready = st { readyAfterAttempt2 = true }
            }
            let stateAfter3Spoofs = await realAdj.syncState()
            check(
                "T15 Spoof/PAD Rejections Count Up To maxConsecutiveFailures Before Lockout",
                spoofChanges == [.unchanged, .unchanged, .engaged]
                    && readyAfterAttempt1
                    && readyAfterAttempt2
                    && stateAfter3Spoofs == AdjudicatorReadinessState.lockedOut(reason: .spoofSuspected),
                "changes=\(spoofChanges) ready1=\(readyAfterAttempt1) ready2=\(readyAfterAttempt2) final=\(stateAfter3Spoofs)"
            )

            // ---------------------------------------------------------------------
            // T16: Reauth Timeout Settings Schema, Backwards-Compatible Decode & Sanitize
            // ---------------------------------------------------------------------
            let legacyNoReauthJSON = """
            {
              "schemaVersion": 1,
              "agentEnabled": true,
              "delayUnlockAfterLock": true,
              "maxFailedAttempts": 5,
              "idleTimeoutSeconds": 120
            }
            """
            let legacyReauthDecoded = try? JSONDecoder().decode(RecognizeMeSettings.self, from: Data(legacyNoReauthJSON.utf8))
            var negSettings = RecognizeMeSettings(reauthTimeoutSeconds: -30)
            negSettings.sanitize()
            var nanSettings = RecognizeMeSettings(reauthTimeoutSeconds: .nan)
            nanSettings.sanitize()
            var lowSettings = RecognizeMeSettings(reauthTimeoutSeconds: 10)
            lowSettings.sanitize()
            var highSettings = RecognizeMeSettings(reauthTimeoutSeconds: 200_000)
            highSettings.sanitize()
            let duo45Settings = RecognizeMeSettings(reauthTimeoutSeconds: 2700)
            let duo45RoundTrip = (try? JSONEncoder().encode(duo45Settings))
                .flatMap { try? JSONDecoder().decode(RecognizeMeSettings.self, from: $0) }
            check(
                "T16 Reauth Timeout Settings Decode, Presets & Sanitization",
                legacyReauthDecoded?.reauthTimeoutSeconds == 0.0
                    && negSettings.reauthTimeoutSeconds == 0.0
                    && nanSettings.reauthTimeoutSeconds == 0.0
                    && lowSettings.reauthTimeoutSeconds == 60.0
                    && highSettings.reauthTimeoutSeconds == 86400.0
                    && duo45RoundTrip?.reauthTimeoutSeconds == 2700.0
                    && RecognizeMeSettings.reauthTimeoutPresetSeconds == [0.0, 900.0, 1800.0, 2700.0, 3600.0, 14400.0],
                "legacy=\(String(describing: legacyReauthDecoded?.reauthTimeoutSeconds)) duo45=\(String(describing: duo45RoundTrip?.reauthTimeoutSeconds))"
            )

            // ---------------------------------------------------------------------
            // T17-T19: Duo-Style 45-Minute Reauth Timeout Enforcement, Clock Rollback & Persistence
            // ---------------------------------------------------------------------
            nonisolated final class FakeClock: @unchecked Sendable {
                private let lock = NSLock()
                private var current: Date
                private var monotonic: TimeInterval

                init(_ start: Date, monotonicStart: TimeInterval = 1_000.0) {
                    self.current = start
                    self.monotonic = monotonicStart
                }

                func now() -> Date { lock.withLock { current } }
                func monotonicNow() -> TimeInterval { lock.withLock { monotonic } }

                func advance(by seconds: TimeInterval) {
                    lock.withLock {
                        current = current.addingTimeInterval(seconds)
                        monotonic += max(0.0, seconds)
                    }
                }

                func set(_ date: Date) {
                    lock.withLock {
                        let delta = date.timeIntervalSince(current)
                        if delta > 0.0 {
                            monotonic += delta
                        }
                        current = date
                    }
                }
            }

            nonisolated final class InMemoryLockoutStore: LockoutStateStoring, @unchecked Sendable {
                private let lock = NSLock()
                private var stored: PersistedLockoutState?
                private var _loadCount: Int = 0
                private var _saveCount: Int = 0
                private var _clearCount: Int = 0

                init(initial: PersistedLockoutState? = nil) { self.stored = initial }

                var loadCount: Int { lock.withLock { _loadCount } }
                var saveCount: Int { lock.withLock { _saveCount } }
                var clearCount: Int { lock.withLock { _clearCount } }

                func load() -> PersistedLockoutState? {
                    lock.withLock {
                        _loadCount += 1
                        return stored
                    }
                }
                func save(_ state: PersistedLockoutState) {
                    lock.withLock {
                        _saveCount += 1
                        stored = state
                    }
                }
                func clear() {
                    lock.withLock {
                        _clearCount += 1
                        stored = nil
                    }
                }
            }

            let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
            let clock = FakeClock(baseDate)
            let memLockoutStore = InMemoryLockoutStore()
            let reauthAdj = UnlockAdjudicator(
                templateVault: tVault,
                escrowVault: eVault,
                calibrator: cal,
                maxConsecutiveFailures: 2,
                lockoutStore: memLockoutStore,
                reauthTimeoutSeconds: 0.0,
                nowProvider: { clock.now() },
                monotonicNowProvider: { clock.monotonicNow() },
                loginSessionTokenProvider: { "boot:BOOT-A|audit:1001" }
            )

            // Helper to run one genuine matching face attempt.
            func runGenuineFaceAttempt(on adj: UnlockAdjudicator, advanceBeforeFinalize: TimeInterval = 0) async -> (beginError: AdjudicatorError?, outcome: OperationOutcome?) {
                let opID = UUID()
                do {
                    try await adj.beginAuthenticationOperation(operationID: opID)
                } catch let err as AdjudicatorError {
                    return (err, nil)
                } catch {
                    return (nil, nil)
                }
                for i in 0..<3 {
                    _ = try? await adj.submitProbeFrame(AdjudicationProbeFrame(
                        operationID: opID,
                        frameIndex: i,
                        timestamp: Double(i) * 0.1,
                        embedding: enrolledVec,
                        rawQualityScore: 0.9,
                        poseDirection: .center,
                        antiSpoofingFramePassed: true
                    ))
                }
                if advanceBeforeFinalize != 0 {
                    clock.advance(by: advanceBeforeFinalize)
                }
                let res = await adj.finalizeOperation(operationID: opID, antiSpoofingVerified: true, spoofSuspected: false)
                if case .success(let outcome) = res {
                    return (nil, outcome)
                }
                return (nil, nil)
            }

            // Disabled (0 s): remains ready after 24 h and reports nil remaining window.
            let remDisabledInitial = await reauthAdj.reauthWindowRemainingSeconds()
            clock.advance(by: 86400)
            let stateDisabled24h = await reauthAdj.syncState()

            // Reset clock & manual auth, then enable Duo-style 45-minute timeout (2700 s).
            clock.set(baseDate)
            await reauthAdj.resetLockoutAfterPasscodeAuth()
            await reauthAdj.updateRuntimePolicy(
                maxConsecutiveFailures: 2,
                templateEvolutionEnabled: true,
                reauthTimeoutSeconds: 2700.0
            )
            let remAt0 = await reauthAdj.reauthWindowRemainingSeconds()

            // At 20 min (1200 s): Face Unlock succeeds, and must NOT reset the 45-min watermark!
            clock.advance(by: 1200)
            let faceAt20m = await runGenuineFaceAttempt(on: reauthAdj)
            let remAfterFaceAt20m = await reauthAdj.reauthWindowRemainingSeconds()

            // Start operation at 44m55s (2695 s), advance +10 s across the 45-min boundary -> finalize fails closed!
            clock.set(baseDate.addingTimeInterval(2695))
            let crossBoundary = await runGenuineFaceAttempt(on: reauthAdj, advanceBeforeFinalize: 10)
            let stateAfter45m = await reauthAdj.syncState()
            let summaryAfter45m = await reauthAdj.readinessSummary()
            let beginAfter45m = await runGenuineFaceAttempt(on: reauthAdj)
            let countersAfter45m = await reauthAdj.counters()

            // Manual Touch ID / password unlock at 46 min resets watermark -> Face Unlock works again!
            clock.set(baseDate.addingTimeInterval(2760))
            await reauthAdj.resetLockoutAfterPasscodeAuth()
            let remAfterManual = await reauthAdj.reauthWindowRemainingSeconds()
            let faceAfterManual = await runGenuineFaceAttempt(on: reauthAdj)

            let crossBoundaryBlocked: Bool
            if case .unlockBlocked(reason: .lockedOut)? = crossBoundary.outcome {
                crossBoundaryBlocked = true
            } else {
                crossBoundaryBlocked = false
            }

            check(
                "T17 Duo 45-Minute Reauth Timeout (Face Unlock Never Resets + Mid-Op Boundary Fail-Closed + Manual Unlock Resets)",
                remDisabledInitial == nil
                    && stateDisabled24h == .ready(enrolledUserCount: 1)
                    && remAt0 == 2700.0
                    && faceAt20m.outcome?.isUnlocked == true
                    && remAfterFaceAt20m == 1500.0
                    && crossBoundaryBlocked
                    && stateAfter45m == .lockedOut(reason: .reauthTimeout)
                    && summaryAfter45m.readinessState == .lockedOut(reason: .reauthTimeout)
                    && summaryAfter45m.reauthRemainingSeconds == 0.0
                    && beginAfter45m.beginError == .lockedOut(.reauthTimeout)
                    && countersAfter45m.lockoutReauthTimeout == 1
                    && remAfterManual == 2700.0
                    && faceAfterManual.outcome?.isUnlocked == true,
                "remAfterFace=\(String(describing: remAfterFaceAt20m)) crossBlocked=\(crossBoundaryBlocked) state45m=\(stateAfter45m) count=\(countersAfter45m.lockoutReauthTimeout) beginErr=\(String(describing: beginAfter45m.beginError))"
            )

            // T18: Clock rollback fail-closed, dynamic policy tightening/disabling, and hard lockout precedence.
            let t18Base = baseDate.addingTimeInterval(5000)
            clock.set(t18Base)
            await reauthAdj.resetLockoutAfterPasscodeAuth()

            // -30 s NTP jitter tolerated; -120 s rollback fails closed.
            clock.set(t18Base.addingTimeInterval(-30))
            let stateSmallJitter = await reauthAdj.syncState()
            clock.set(t18Base.addingTimeInterval(-120))
            let stateRollback = await reauthAdj.syncState()

            // Dynamic policy adjustment at +20 min: 45m -> 15m locks out; 15m -> 45m or Off immediately unlocks readiness.
            clock.set(t18Base.addingTimeInterval(1200))
            await reauthAdj.updateRuntimePolicy(maxConsecutiveFailures: 2, templateEvolutionEnabled: true, reauthTimeoutSeconds: 900.0)
            let stateTightened15m = await reauthAdj.syncState()
            await reauthAdj.updateRuntimePolicy(maxConsecutiveFailures: 2, templateEvolutionEnabled: true, reauthTimeoutSeconds: 0.0)
            let stateDisabledAgain = await reauthAdj.syncState()

            // Re-enable 45m, expire, verify `recordManualAuthWatermark()` clears `.reauthTimeout`...
            await reauthAdj.updateRuntimePolicy(maxConsecutiveFailures: 2, templateEvolutionEnabled: true, reauthTimeoutSeconds: 2700.0)
            clock.set(t18Base.addingTimeInterval(3000))
            let expiredBeforeWatermark = await reauthAdj.syncState()
            await reauthAdj.recordManualAuthWatermark()
            let readyAfterWatermark = await reauthAdj.syncState()

            // ...but explicit spoof lockout takes precedence and is NOT cleared by disabling timeout or calling watermark!
            for _ in 0..<2 {
                let opS = UUID()
                try? await reauthAdj.beginAuthenticationOperation(operationID: opS)
                for i in 0..<3 {
                    _ = try? await reauthAdj.submitProbeFrame(AdjudicationProbeFrame(
                        operationID: opS, frameIndex: i, timestamp: Double(i) * 0.1,
                        embedding: enrolledVec, rawQualityScore: 0.9, poseDirection: .center, antiSpoofingFramePassed: true
                    ))
                }
                _ = await reauthAdj.finalizeOperation(operationID: opS, antiSpoofingVerified: false, spoofSuspected: true)
            }
            await reauthAdj.updateRuntimePolicy(maxConsecutiveFailures: 2, templateEvolutionEnabled: true, reauthTimeoutSeconds: 0.0)
            await reauthAdj.recordManualAuthWatermark()
            let stateSpoofStillLatched = await reauthAdj.syncState()

            check(
                "T18 Clock Rollback Fail-Closed + Dynamic Policy Changes + Hard Lockout Precedence",
                stateSmallJitter == .ready(enrolledUserCount: 1)
                    && stateRollback == .lockedOut(reason: .reauthTimeout)
                    && stateTightened15m == .lockedOut(reason: .reauthTimeout)
                    && stateDisabledAgain == .ready(enrolledUserCount: 1)
                    && expiredBeforeWatermark == .lockedOut(reason: .reauthTimeout)
                    && readyAfterWatermark == .ready(enrolledUserCount: 1)
                    && stateSpoofStillLatched == .lockedOut(reason: .spoofSuspected),
                "jitter=\(stateSmallJitter) rollback=\(stateRollback) tight15m=\(stateTightened15m) spoofLatched=\(stateSpoofStillLatched)"
            )

            // T19: Persistence across same-session restart (no bypass) vs new login session (reboot/login resets) + legacy JSON decode.
            let t19Base = baseDate.addingTimeInterval(10_000)
            clock.set(t19Base)
            let persistStore = InMemoryLockoutStore()
            let adjRun1 = UnlockAdjudicator(
                templateVault: tVault,
                escrowVault: eVault,
                calibrator: cal,
                maxConsecutiveFailures: 5,
                lockoutStore: persistStore,
                reauthTimeoutSeconds: 2700.0,
                nowProvider: { clock.now() },
                monotonicNowProvider: { clock.monotonicNow() },
                loginSessionTokenProvider: { "boot:BOOT-1|audit:500" }
            )
            let stateWithoutAuthRecord = await adjRun1.syncState()
            let remainingWithoutAuthRecord = await adjRun1.reauthWindowRemainingSeconds()
            let beginWithoutAuthRecord = await runGenuineFaceAttempt(on: adjRun1)
            let noStartupWriteMissingRecord = (persistStore.saveCount == 0 && persistStore.load() == nil)
            await adjRun1.resetLockoutAfterPasscodeAuth()

            // Advance 46 min and simulate agent relaunch in the SAME macOS login session -> MUST stay locked out!
            clock.advance(by: 2760)
            let adjRun2SameSession = UnlockAdjudicator(
                templateVault: tVault,
                escrowVault: eVault,
                calibrator: cal,
                maxConsecutiveFailures: 5,
                lockoutStore: persistStore,
                reauthTimeoutSeconds: 2700.0,
                nowProvider: { clock.now() },
                monotonicNowProvider: { clock.monotonicNow() },
                loginSessionTokenProvider: { "boot:BOOT-1|audit:500" }
            )
            let stateSameSessionRestart = await adjRun2SameSession.syncState()

            // Simulate reboot / fresh macOS password login (new session token) -> MUST reset watermark & be ready!
            let adjRun3NewBoot = UnlockAdjudicator(
                templateVault: tVault,
                escrowVault: eVault,
                calibrator: cal,
                maxConsecutiveFailures: 5,
                lockoutStore: persistStore,
                reauthTimeoutSeconds: 2700.0,
                nowProvider: { clock.now() },
                monotonicNowProvider: { clock.monotonicNow() },
                loginSessionTokenProvider: { "boot:BOOT-2|audit:501" }
            )
            let stateNewLoginSession = await adjRun3NewBoot.syncState()
            let remNewLoginSession = await adjRun3NewBoot.reauthWindowRemainingSeconds()

            // Legacy PersistedLockoutState JSON lacking the two new keys decodes cleanly.
            let legacyPersistedJSON = #"{"consecutiveFailures":2,"lockoutReason":"consecutiveFailures"}"#
            let decodedLegacyLockout = try? JSONDecoder().decode(PersistedLockoutState.self, from: Data(legacyPersistedJSON.utf8))
            let legacyStore = InMemoryLockoutStore(initial: PersistedLockoutState(
                consecutiveFailures: 0,
                lockoutReason: nil,
                lastManualAuthAtEpochSeconds: nil,
                loginSessionToken: "boot:BOOT-2|audit:501"
            ))
            let adjLegacy = UnlockAdjudicator(
                templateVault: tVault,
                escrowVault: eVault,
                calibrator: cal,
                lockoutStore: legacyStore,
                reauthTimeoutSeconds: 2700.0,
                nowProvider: { clock.now() },
                monotonicNowProvider: { clock.monotonicNow() },
                loginSessionTokenProvider: { "boot:BOOT-2|audit:501" }
            )
            let stateWithMissingTimestamp = await adjLegacy.syncState()
            let beginWithMissingTimestamp = await runGenuineFaceAttempt(on: adjLegacy)
            let noStartupWriteMissingTimestamp = (legacyStore.saveCount == 0 && legacyStore.load()?.lastManualAuthAtEpochSeconds == nil)

            check(
                "T19 Persistence (Missing Auth Record Blocks Unlock + Zero Startup Writes + Begin Rejection + New Login Session Resets + Legacy Decode)",
                stateWithoutAuthRecord == .lockedOut(reason: .reauthTimeout)
                    && remainingWithoutAuthRecord == 0.0
                    && beginWithoutAuthRecord.beginError == .lockedOut(.reauthTimeout)
                    && noStartupWriteMissingRecord
                    && stateWithMissingTimestamp == .lockedOut(reason: .reauthTimeout)
                    && beginWithMissingTimestamp.beginError == .lockedOut(.reauthTimeout)
                    && noStartupWriteMissingTimestamp
                    && stateSameSessionRestart == .lockedOut(reason: .reauthTimeout)
                    && stateNewLoginSession == .ready(enrolledUserCount: 1)
                    && remNewLoginSession == 2700.0
                    && decodedLegacyLockout?.consecutiveFailures == 2
                    && decodedLegacyLockout?.lockoutReason == .consecutiveFailures
                    && decodedLegacyLockout?.lastManualAuthAtEpochSeconds == nil
                    && decodedLegacyLockout?.lastManualAuthMonotonicSeconds == nil
                    && decodedLegacyLockout?.loginSessionToken == nil,
                "missingRecord=\(stateWithoutAuthRecord) beginMissing=\(String(describing: beginWithoutAuthRecord.beginError)) noStartupWrite=\(noStartupWriteMissingRecord && noStartupWriteMissingTimestamp) missingTs=\(stateWithMissingTimestamp) beginMissingTs=\(String(describing: beginWithMissingTimestamp.beginError)) sameSession=\(stateSameSessionRestart) newBoot=\(stateNewLoginSession)"
            )

            // ---------------------------------------------------------------------
            // T20: Monotonic Reauth Clock (Wall Rollback / Forward Jump / Dual-Anchor Restart / Related Windows)
            // ---------------------------------------------------------------------
            nonisolated final class DualFakeClock: @unchecked Sendable {
                private let lock = NSLock()
                private var wall: Date
                private var mono: TimeInterval?

                init(wall: Date, monotonic: TimeInterval) {
                    self.wall = wall
                    self.mono = monotonic
                }

                func wallNow() -> Date { lock.withLock { wall } }
                func monotonicNow() -> TimeInterval? { lock.withLock { mono } }

                func advanceBoth(by seconds: TimeInterval) {
                    lock.withLock {
                        wall = wall.addingTimeInterval(seconds)
                        if let m = mono { mono = m + seconds }
                    }
                }

                func setWallOnly(_ newWall: Date) {
                    lock.withLock { wall = newWall }
                }

                func shiftWallOnly(by seconds: TimeInterval) {
                    lock.withLock { wall = wall.addingTimeInterval(seconds) }
                }

                func setMonotonicOnly(_ newMono: TimeInterval?) {
                    lock.withLock { mono = newMono }
                }
            }

            // T20a: Expired window + wall rollback into `[lastManualAuthAt - 60s, lastManualAuthAt + timeout)` MUST fail closed!
            do {
                let authWall = Date(timeIntervalSince1970: 1_850_000_000)
                let dualClock = DualFakeClock(wall: authWall, monotonic: 10_000.0)
                let store = InMemoryLockoutStore()
                let adj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: store,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-M1|audit:700" }
                )
                await adj.resetLockoutAfterPasscodeAuth()

                // Advance 50 min (3000s > 2700s): window expires.
                dualClock.advanceBoth(by: 3000.0)
                let expiredBeforeRollback = await adj.syncState()

                // Roll wall clock back across the entire former bypass interval `[W0 - 60s, W0 + 2700s)`.
                let probeOffsets: [TimeInterval] = [-59.0, -30.0, 0.0, 100.0, 1200.0, 2699.0]
                var allBlocked = true
                for offset in probeOffsets {
                    dualClock.setWallOnly(authWall.addingTimeInterval(offset))
                    let st = await adj.syncState()
                    let rem = await adj.reauthWindowRemainingSeconds()
                    let attempt = await runGenuineFaceAttempt(on: adj)
                    if st != .lockedOut(reason: .reauthTimeout)
                        || rem != 0.0
                        || attempt.beginError != .lockedOut(.reauthTimeout) {
                        allBlocked = false
                        break
                    }
                }

                check(
                    "T20a Expired Reauth Window Cannot Be Resurrected by Wall-Clock Rollback Into [W0-60s, W0+timeout)",
                    expiredBeforeRollback == .lockedOut(reason: .reauthTimeout) && allBlocked,
                    "expiredBefore=\(expiredBeforeRollback) allOffsetsBlocked=\(allBlocked)"
                )
            }

            // T20b: Same-session wall rollback (inside window) & wall forward jump NEVER alter monotonic remaining duration!
            do {
                let authWall = Date(timeIntervalSince1970: 1_850_100_000)
                let dualClock = DualFakeClock(wall: authWall, monotonic: 20_000.0)
                let store = InMemoryLockoutStore()
                let adj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: store,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-M2|audit:701" }
                )
                await adj.resetLockoutAfterPasscodeAuth()

                // 20 min elapsed -> 1500s left.
                dualClock.advanceBoth(by: 1200.0)
                let remBeforeSkew = await adj.reauthWindowRemainingSeconds()

                // Roll wall clock back 10 min into `[W0, W0 + timeout)` -> remaining stays exact 1500s (cannot extend!).
                dualClock.setWallOnly(authWall.addingTimeInterval(600.0))
                let stateAfterMidRollback = await adj.syncState()
                let remAfterMidRollback = await adj.reauthWindowRemainingSeconds()

                // Jump wall clock forward +2 hours (way past W0 + 2700s) -> remaining stays exact 1500s!
                dualClock.setWallOnly(authWall.addingTimeInterval(8400.0))
                let stateAfterForwardJump = await adj.syncState()
                let remAfterForwardJump = await adj.reauthWindowRemainingSeconds()

                // Advance monotonic by 1499s (total 2699s) -> still 1s left; +1s (2700s) -> expires strictly on monotonic!
                dualClock.advanceBoth(by: 1499.0)
                let stateAt2699 = await adj.syncState()
                let remAt2699 = await adj.reauthWindowRemainingSeconds()
                dualClock.advanceBoth(by: 1.0)
                let stateAt2700 = await adj.syncState()
                let remAt2700 = await adj.reauthWindowRemainingSeconds()
                let beginAt2700 = await runGenuineFaceAttempt(on: adj)

                check(
                    "T20b Monotonic Duration Immune to Wall Rollback & Forward Jump (Expires Strictly on Monotonic Elapsed)",
                    remBeforeSkew == 1500.0
                        && stateAfterMidRollback == .ready(enrolledUserCount: 1)
                        && remAfterMidRollback == 1500.0
                        && stateAfterForwardJump == .ready(enrolledUserCount: 1)
                        && remAfterForwardJump == 1500.0
                        && stateAt2699 == .ready(enrolledUserCount: 1)
                        && remAt2699 == 1.0
                        && stateAt2700 == .lockedOut(reason: .reauthTimeout)
                        && remAt2700 == 0.0
                        && beginAt2700.beginError == .lockedOut(.reauthTimeout),
                    "remSkew=\(String(describing: remAfterMidRollback)) remFwd=\(String(describing: remAfterForwardJump)) st2699=\(stateAt2699) st2700=\(stateAt2700)"
                )
            }

            // T20c: Cross-restart dual-anchor verification (aligned passes; wall earlier / drift > 60s / missing mono / regressed mono all fail closed).
            do {
                let authWall = Date(timeIntervalSince1970: 1_850_200_000)
                let dualClock = DualFakeClock(wall: authWall, monotonic: 30_000.0)
                let store = InMemoryLockoutStore()
                let adj1 = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: store,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-M3|audit:702" }
                )
                await adj1.resetLockoutAfterPasscodeAuth()

                func reloadAndCheck() async -> (AdjudicatorReadinessState, TimeInterval?) {
                    let reloaded = UnlockAdjudicator(
                        templateVault: tVault,
                        escrowVault: eVault,
                        calibrator: cal,
                        lockoutStore: store,
                        reauthTimeoutSeconds: 2700.0,
                        nowProvider: { dualClock.wallNow() },
                        monotonicNowProvider: { dualClock.monotonicNow() },
                        loginSessionTokenProvider: { "boot:BOOT-M3|audit:702" }
                    )
                    return (await reloaded.syncState(), await reloaded.reauthWindowRemainingSeconds())
                }

                // 1. Aligned restart (+20m with minor +15s NTP drift) -> restores anchor, rem == 1500s.
                dualClock.advanceBoth(by: 1200.0)
                dualClock.shiftWallOnly(by: 15.0)
                let aligned = await reloadAndCheck()

                // 2. Restart with wall clock earlier than recorded auth time (even -10s) -> fail closed!
                dualClock.setWallOnly(authWall.addingTimeInterval(-10.0))
                let wallEarlier = await reloadAndCheck()

                // 3. Restart with rollback drift > 60s (mono=+1200s, wall=+600s -> drift=-600s) -> fail closed!
                dualClock.setWallOnly(authWall.addingTimeInterval(600.0))
                let rollbackDrift = await reloadAndCheck()

                // 4. Restart with forward jump drift > 60s (mono=+1200s, wall=+2000s -> drift=+800s) -> fail closed!
                dualClock.setWallOnly(authWall.addingTimeInterval(2000.0))
                let forwardDrift = await reloadAndCheck()

                // 5. Restart with regressed monotonic clock (mono < recorded mono) -> fail closed!
                dualClock.setWallOnly(authWall.addingTimeInterval(100.0))
                dualClock.setMonotonicOnly(29_900.0)
                let regressedMono = await reloadAndCheck()

                // 6. Restart with wall-only legacy record lacking monotonic anchor -> fail closed!
                let wallOnlyStore = InMemoryLockoutStore(initial: PersistedLockoutState(
                    consecutiveFailures: 0,
                    lockoutReason: nil,
                    lastManualAuthAtEpochSeconds: authWall.timeIntervalSince1970,
                    lastManualAuthMonotonicSeconds: nil,
                    loginSessionToken: "boot:BOOT-M3|audit:702"
                ))
                dualClock.setWallOnly(authWall.addingTimeInterval(100.0))
                dualClock.setMonotonicOnly(30_100.0)
                let wallOnlyAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: wallOnlyStore,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-M3|audit:702" }
                )
                let wallOnlyState = await wallOnlyAdj.syncState()

                check(
                    "T20c Cross-Restart Dual-Anchor Validation (Aligned Restores; Earlier Wall / Drift / Missing or Regressed Monotonic Fail Closed)",
                    aligned.0 == .ready(enrolledUserCount: 1)
                        && aligned.1 == 1500.0
                        && wallEarlier.0 == .lockedOut(reason: .reauthTimeout)
                        && rollbackDrift.0 == .lockedOut(reason: .reauthTimeout)
                        && forwardDrift.0 == .lockedOut(reason: .reauthTimeout)
                        && regressedMono.0 == .lockedOut(reason: .reauthTimeout)
                        && wallOnlyState == .lockedOut(reason: .reauthTimeout),
                    "aligned=\(aligned) wallEarlier=\(wallEarlier.0) rollbackDrift=\(rollbackDrift.0) fwdDrift=\(forwardDrift.0) regressedMono=\(regressedMono.0) wallOnly=\(wallOnlyState)"
                )
            }

            // T20d: Related security windows hardened with monotonic clock (PasswordInjector receipt freshness + 30s ConfirmationWindow).
            do {
                let authWall = Date(timeIntervalSince1970: 1_850_300_000)
                let dualClock = DualFakeClock(wall: authWall, monotonic: 40_000.0)

                // 1. Receipt freshness uses monotonic time: advancing monotonic by 6s (>5s limit) while rolling wall back -10s MUST expire receipt!
                let receiptAdj = MockUnlockAdjudicator()
                let receipt = UnlockAuthorizationReceipt(
                    receiptID: UUID(),
                    operationID: UUID(),
                    userID: uid,
                    issuedAt: authWall,
                    issuedAtMonotonicSeconds: dualClock.monotonicNow(),
                    escrowKeyTag: eVault.escrowKeyTag
                )
                await receiptAdj.recordUnlocked(receipt)
                let missingMonoReceipt = UnlockAuthorizationReceipt(
                    receiptID: UUID(),
                    operationID: UUID(),
                    userID: uid,
                    issuedAt: authWall,
                    issuedAtMonotonicSeconds: nil,
                    escrowKeyTag: eVault.escrowKeyTag
                )
                await receiptAdj.recordUnlocked(missingMonoReceipt)

                let focus = MockPasswordFocusChecker()
                let poster = RecordingKeystrokePoster()
                let injector = LockScreenPasswordInjector(
                    escrowVault: eVault,
                    focusChecker: focus,
                    eventPoster: poster,
                    interCharacterDelayMilliseconds: 0,
                    preReturnDelayMilliseconds: 0,
                    postWakeSettleMilliseconds: 0,
                    initialLockUISettleMilliseconds: 0,
                    revealPasswordFieldBeforeTyping: false,
                    maxReceiptAgeSeconds: 5.0,
                    monotonicNowProvider: { dualClock.monotonicNow() }
                )

                // Advance monotonic 6s (> 5s maxReceiptAge) while rolling wall clock backward -> MUST abort `.receiptExpired`!
                dualClock.setMonotonicOnly(40_006.0)
                dualClock.setWallOnly(authWall.addingTimeInterval(-10.0))
                let expiredOutcome = await injector.redeemAndInject(receipt: receipt, adjudicator: receiptAdj)
                let missingMonoOutcome = await injector.redeemAndInject(receipt: missingMonoReceipt, adjudicator: receiptAdj)

                // 2. 30 s ConfirmationWindow uses monotonic time: advancing monotonic 31s while rolling wall clock back -20s MUST expire!
                let confClock = DualFakeClock(wall: authWall, monotonic: 50_000.0)
                let confAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    maxConsecutiveFailures: 10,
                    persistLockoutState: false,
                    reauthPolicy: .disabled,
                    nowProvider: { confClock.wallNow() },
                    monotonicNowProvider: { confClock.monotonicNow() }
                )
                // Construct a gray-zone near-miss vector (`cos ~ 0.44` against `enrolledVec`).
                var nearMissVec = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
                nearMissVec[0] = 0.44
                nearMissVec[2] = sqrtf(1.0 - 0.44 * 0.44)
                let nearOp = UUID()
                try? await confAdj.beginAuthenticationOperation(operationID: nearOp)
                for i in 0..<3 {
                    _ = try? await confAdj.submitProbeFrame(AdjudicationProbeFrame(
                        operationID: nearOp,
                        frameIndex: i,
                        timestamp: Double(i) * 0.1,
                        embedding: nearMissVec,
                        rawQualityScore: 0.90,
                        poseDirection: .center,
                        antiSpoofingFramePassed: true,
                        detectionConfidence: 0.95,
                        captureQuality: 0.85,
                        isExtremePose: false,
                        detectedFaceCount: 1,
                        perFrameLivenessPassed: true
                    ))
                }
                _ = await confAdj.finalizeOperation(operationID: nearOp, antiSpoofingVerified: true, spoofSuspected: false)
                let hadPending = await confAdj.hasPendingConfirmationWindowForVerification()

                // Advance monotonic by 31s (> 30s) while keeping wall clock only +5s ahead!
                confClock.setMonotonicOnly(50_031.0)
                confClock.setWallOnly(authWall.addingTimeInterval(5.0))
                let confirmOutcome = await confAdj.confirmPendingUpdateWindow()

                // 3. Monotonic clock failure (`nil`) during `finalizeOperation` even with `reauthPolicy == .disabled`
                //    MUST fail closed (`.unlockBlocked(.vaultError)`) without incrementing `totalUnlocked`!
                let brokenClockAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    maxConsecutiveFailures: 5,
                    persistLockoutState: false,
                    reauthPolicy: .disabled,
                    nowProvider: { authWall },
                    monotonicNowProvider: { nil }
                )
                let brokenClockAttempt = await runGenuineFaceAttempt(on: brokenClockAdj)
                let brokenClockCounters = await brokenClockAdj.counters()
                let brokenClockBlocked: Bool
                if case .unlockBlocked(reason: .vaultError)? = brokenClockAttempt.outcome {
                    brokenClockBlocked = true
                } else {
                    brokenClockBlocked = false
                }

                check(
                    "T20d Related Security Windows Hardened With Monotonic Clock (Receipt Freshness + 30s Confirmation + Nil-Clock Finalize)",
                    expiredOutcome == .aborted(.receiptExpired)
                        && missingMonoOutcome == .aborted(.receiptExpired)
                        && hadPending
                        && confirmOutcome == .discarded(reason: "confirmation_window_expired")
                        && brokenClockBlocked
                        && brokenClockCounters.totalUnlocked == 0,
                    "receiptExpired=\(expiredOutcome) missingMono=\(missingMonoOutcome) confirmOutcome=\(confirmOutcome) brokenClockBlocked=\(brokenClockBlocked) unlocked=\(brokenClockCounters.totalUnlocked)"
                )
            }

            // ---------------------------------------------------------------------
            // T21: Startup Policy-Before-Listeners Race & Explicit `.uninitialized` Policy State
            // ---------------------------------------------------------------------
            nonisolated final class MockFacePrintProvider: FacePrintModelProvider, Sendable {
                let kind: FacePrintProviderKind = .coreMLArcFace
                let providerIdentifier: String = "mock-provider"
                let inputSideLength: Int = 112
                let isAvailable: Bool = true
                func extractFacePrint(from crop: GrayscaleFaceCrop) throws -> FacePrintOutput {
                    FacePrintOutput(
                        embedding: [Float](repeating: 0, count: FacePrintOutput.embeddingDimension),
                        confidence: 0.9,
                        inferenceMilliseconds: 1.0,
                        providerID: providerIdentifier
                    )
                }
            }

            // T21a: Uninitialized `UnlockAdjudicator` fails closed everywhere until `updateRuntimePolicy` runs.
            do {
                let uninitStore = InMemoryLockoutStore()
                let uninitAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: uninitStore,
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-P1|audit:800" }
                )
                // Even if manual auth already occurred, uninitialized policy MUST fail closed!
                await uninitAdj.resetLockoutAfterPasscodeAuth()

                let policyBefore = await uninitAdj.currentReauthPolicy()
                let stateBefore = await uninitAdj.syncState()
                let summaryBefore = await uninitAdj.readinessSummary()
                let remBefore = await uninitAdj.reauthWindowRemainingSeconds()
                let beginBefore = await runGenuineFaceAttempt(on: uninitAdj)
                let countersBefore = await uninitAdj.counters()

                nonisolated final class PrecheckCaptureBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var value: AdjudicatorReadinessState? = nil
                    func set(_ v: AdjudicatorReadinessState) { lock.withLock { value = v } }
                    func get() -> AdjudicatorReadinessState? { lock.withLock { value } }
                }
                let precheckBox = PrecheckCaptureBox()
                let session = AuthenticationSession(
                    provider: MockFacePrintProvider(),
                    adjudicator: uninitAdj
                )
                let sessionStarted = await session.start(operationID: UUID()) { result in
                    if case .precheckFailure(let readiness) = result {
                        precheckBox.set(readiness)
                    }
                }
                let capturedPrecheck = precheckBox.get()

                // Applying policy transitions explicitly from `.uninitialized` -> `.disabled` / `.enabled`.
                await uninitAdj.updateRuntimePolicy(
                    maxConsecutiveFailures: 5,
                    templateEvolutionEnabled: true,
                    reauthTimeoutSeconds: 0.0
                )
                let policyDisabled = await uninitAdj.currentReauthPolicy()
                let stateDisabled = await uninitAdj.syncState()
                let remDisabled = await uninitAdj.reauthWindowRemainingSeconds()

                await uninitAdj.updateRuntimePolicy(
                    maxConsecutiveFailures: 5,
                    templateEvolutionEnabled: true,
                    reauthTimeoutSeconds: 2700.0
                )
                let policyEnabled = await uninitAdj.currentReauthPolicy()
                let stateEnabled = await uninitAdj.syncState()
                let remEnabled = await uninitAdj.reauthWindowRemainingSeconds()

                check(
                    "T21a Uninitialized Reauth Policy Explicitly Fail-Closed Until updateRuntimePolicy Completes",
                    policyBefore == .uninitialized
                        && stateBefore == .lockedOut(reason: .system)
                        && summaryBefore.readinessState == .lockedOut(reason: .system)
                        && summaryBefore.reauthRemainingSeconds == 0.0
                        && remBefore == 0.0
                        && beginBefore.beginError == .lockedOut(.system)
                        && countersBefore.lockoutReauthTimeout == 0
                        && !sessionStarted
                        && capturedPrecheck == .lockedOut(reason: .system)
                        && policyDisabled == .disabled
                        && stateDisabled == .ready(enrolledUserCount: 1)
                        && remDisabled == nil
                        && policyEnabled == .enabled(seconds: 2700.0)
                        && stateEnabled == .ready(enrolledUserCount: 1)
                        && remEnabled == 2700.0,
                    "before=\(stateBefore) begin=\(String(describing: beginBefore.beginError)) session=\(sessionStarted) disabled=\(stateDisabled) enabled=\(stateEnabled)"
                )
            }

            // T21b: Real `LockScreenUnlockAgent.start()` applies policy BEFORE starting lock/wake listeners!
            do {
                let agentTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-agent-startup-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: agentTmp) }

                nonisolated final class MigrationGateBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var _calls = 0
                    private var entered = false
                    private var enteredCont: CheckedContinuation<Bool, Never>? = nil
                    private let releaseSem = DispatchSemaphore(value: 0)

                    var calls: Int { lock.withLock { _calls } }

                    func markEnteredAndBlock() {
                        let contToResume: CheckedContinuation<Bool, Never>? = lock.withLock {
                            _calls += 1
                            entered = true
                            let c = enteredCont
                            enteredCont = nil
                            return c
                        }
                        contToResume?.resume(returning: true)
                        _ = releaseSem.wait(timeout: .now() + 5.0)
                    }

                    func waitUntilEntered() async -> Bool {
                        await withCheckedContinuation { cont in
                            let alreadyEntered: Bool = lock.withLock {
                                if entered {
                                    return true
                                }
                                enteredCont = cont
                                return false
                            }
                            if alreadyEntered {
                                cont.resume(returning: true)
                            }
                        }
                    }

                    func release() {
                        releaseSem.signal()
                    }
                }
                let migrationGate = MigrationGateBox()

                let agentStore = InMemoryLockoutStore()
                let agentAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: agentStore,
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-P2|audit:801" }
                )
                let runtime = RecognitionPipelineRuntime(adjudicator: agentAdj)
                let fakeMonitor = LockScreenSessionMonitor(
                    deferInitialQuery: true,
                    sessionLockedProvider: { false },
                    lockUIShowingProvider: { false },
                    screenSaverRunningProvider: { false }
                )
                let cfg = LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false,
                    startIslandController: false,
                    publishSystemStatusSnapshots: false,
                    muteAudio: true,
                    maxFailedAttempts: 5,
                    attemptTimeoutSeconds: 120.0,
                    reauthTimeoutSeconds: 2700.0,
                    eventLogURL: agentTmp.appendingPathComponent("agent-events.jsonl")
                )
                let agent = LockScreenUnlockAgent(
                    configuration: cfg,
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 2700.0),
                    preserveConfigurationLimits: true,
                    pipelineRuntime: runtime,
                    externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                    sessionMonitor: fakeMonitor,
                    legacyKeychainMigrationHandler: {
                        migrationGate.markEnteredAndBlock()
                        return .alreadyCompleted
                    }
                )

                agent.start()
                // Wait until `policyReadyTask` is actively mid-flight before `updateRuntimePolicy`.
                let enteredInTime = await migrationGate.waitUntilEntered()
                let policyMidStartup = agent.startupPolicyState
                let monitorActiveMidStartup = agent.sessionMonitor.isMonitoring
                let workspaceObsMidStartup = agent.hasInstalledWorkspaceObservers
                let adjPolicyMidStartup = await agentAdj.currentReauthPolicy()
                let adjStateMidStartup = await agentAdj.syncState()

                // Allow startup policy application to complete and await full startup ordering.
                migrationGate.release()
                await agent.waitForStartupReady()

                let policyAfterStartup = agent.startupPolicyState
                let monitorActiveAfterStartup = agent.sessionMonitor.isMonitoring
                let workspaceObsAfterStartup = agent.hasInstalledWorkspaceObservers
                let adjPolicyAfterStartup = await agentAdj.currentReauthPolicy()
                let adjStateAfterStartup = await agentAdj.syncState()
                let totalMigrationCalls = migrationGate.calls

                agent.stop()
                let stoppedCleanly = (!agent.isRunning
                    && agent.startupPolicyState == .uninitialized
                    && !agent.sessionMonitor.isMonitoring
                    && !agent.hasInstalledWorkspaceObservers)

                check(
                    "T21b LockScreenUnlockAgent.start() Completes Policy Application Before Enabling Lock/Wake Listeners",
                    enteredInTime
                        && policyMidStartup == .uninitialized
                        && !monitorActiveMidStartup
                        && !workspaceObsMidStartup
                        && adjPolicyMidStartup == .uninitialized
                        && adjStateMidStartup == .lockedOut(reason: .system)
                        && policyAfterStartup == .ready(reauthPolicy: .enabled(seconds: 2700.0))
                        && monitorActiveAfterStartup
                        && workspaceObsAfterStartup
                        && adjPolicyAfterStartup == .enabled(seconds: 2700.0)
                        && adjStateAfterStartup == .lockedOut(reason: .reauthTimeout)
                        && totalMigrationCalls == 1
                        && stoppedCleanly,
                    "mid=(policy:\(policyMidStartup),mon:\(monitorActiveMidStartup),ws:\(workspaceObsMidStartup),adj:\(adjStateMidStartup)) after=(policy:\(policyAfterStartup),mon:\(monitorActiveAfterStartup),ws:\(workspaceObsAfterStartup),adj:\(adjStateAfterStartup))"
                )
            }

            // T21c: Migration failure stays fail-closed even when reauthTimeout == 0s, AND rapid start->stop->start
            //       never lets a stale generation's `defer` clobber the active generation's `policyReadyTask`!
            do {
                let raceTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-agent-race-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: raceTmp) }

                // 1. Failed migration with `reauthTimeoutSeconds == 0.0` (disabled) MUST stay fail-closed!
                let failMigStore = InMemoryLockoutStore()
                let failMigAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: failMigStore,
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-P3|audit:802" }
                )
                let failMigAgent = LockScreenUnlockAgent(
                    configuration: LockScreenUnlockAgentConfiguration(
                        attachToCGSSpace: false,
                        startIslandController: false,
                        publishSystemStatusSnapshots: false,
                        muteAudio: true,
                        maxFailedAttempts: 5,
                        attemptTimeoutSeconds: 120.0,
                        reauthTimeoutSeconds: 0.0,
                        eventLogURL: raceTmp.appendingPathComponent("fail-mig-events.jsonl")
                    ),
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 0.0),
                    preserveConfigurationLimits: true,
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: failMigAdj),
                    externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                    sessionMonitor: LockScreenSessionMonitor(
                        deferInitialQuery: true,
                        sessionLockedProvider: { false },
                        lockUIShowingProvider: { false },
                        screenSaverRunningProvider: { false }
                    ),
                    legacyKeychainMigrationHandler: { .failed(failedItemCount: 1) }
                )
                failMigAgent.start()
                await failMigAgent.waitForStartupReady()
                let stateAfterMigFail = failMigAgent.startupPolicyState
                let monitorAfterMigFail = failMigAgent.sessionMonitor.isMonitoring
                let wsAfterMigFail = failMigAgent.hasInstalledWorkspaceObservers
                let adjAfterMigFail = await failMigAdj.syncState()

                // Settings reload MUST NOT unlock a migration failure!
                await failMigAgent.applySettings(RecognizeMeSettings(reauthTimeoutSeconds: 0.0))
                let stateAfterSettingsEdit = failMigAgent.startupPolicyState
                let adjAfterSettingsEdit = await failMigAdj.syncState()
                failMigAgent.stop()

                // 2. Rapid `start() -> stop() -> start()` generation isolation!
                nonisolated final class TwoStageGateBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var count = 0
                    private var entered1 = false
                    private var entered2 = false
                    private var cont1: CheckedContinuation<Void, Never>? = nil
                    private var cont2: CheckedContinuation<Void, Never>? = nil
                    private let sem1 = DispatchSemaphore(value: 0)
                    private let sem2 = DispatchSemaphore(value: 0)

                    func enterAndBlock() {
                        let (idx, cont): (Int, CheckedContinuation<Void, Never>?) = lock.withLock {
                            count += 1
                            let current = count
                            if current == 1 {
                                entered1 = true
                                let c = cont1; cont1 = nil
                                return (1, c)
                            } else {
                                entered2 = true
                                let c = cont2; cont2 = nil
                                return (2, c)
                            }
                        }
                        cont?.resume()
                        if idx == 1 {
                            _ = sem1.wait(timeout: .now() + 5.0)
                        } else {
                            _ = sem2.wait(timeout: .now() + 5.0)
                        }
                    }

                    func waitFirst() async {
                        await withCheckedContinuation { cont in
                            let already = lock.withLock {
                                if entered1 { return true }
                                cont1 = cont
                                return false
                            }
                            if already { cont.resume() }
                        }
                    }

                    func waitSecond() async {
                        await withCheckedContinuation { cont in
                            let already = lock.withLock {
                                if entered2 { return true }
                                cont2 = cont
                                return false
                            }
                            if already { cont.resume() }
                        }
                    }

                    func releaseFirst() { sem1.signal() }
                    func releaseSecond() { sem2.signal() }
                }

                let twoGate = TwoStageGateBox()
                let restartAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: InMemoryLockoutStore(),
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-P4|audit:803" }
                )
                let restartAgent = LockScreenUnlockAgent(
                    configuration: LockScreenUnlockAgentConfiguration(
                        attachToCGSSpace: false,
                        startIslandController: false,
                        publishSystemStatusSnapshots: false,
                        muteAudio: true,
                        maxFailedAttempts: 5,
                        attemptTimeoutSeconds: 120.0,
                        reauthTimeoutSeconds: 2700.0,
                        eventLogURL: raceTmp.appendingPathComponent("restart-events.jsonl")
                    ),
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 2700.0),
                    preserveConfigurationLimits: true,
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: restartAdj),
                    externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                    sessionMonitor: LockScreenSessionMonitor(
                        deferInitialQuery: true,
                        sessionLockedProvider: { false },
                        lockUIShowingProvider: { false },
                        screenSaverRunningProvider: { false }
                    ),
                    legacyKeychainMigrationHandler: {
                        twoGate.enterAndBlock()
                        return .alreadyCompleted
                    }
                )

                // Generation 1 starts and blocks inside migration; stop() + start() begins Generation 2.
                restartAgent.start()
                await twoGate.waitFirst()
                restartAgent.stop()
                restartAgent.start()
                await twoGate.waitSecond()

                // Release stale Generation 1 while Generation 2 is still in flight; yield so Gen 1's `defer` executes!
                twoGate.releaseFirst()
                try? await Task.sleep(for: .milliseconds(30))

                // Generation 2's `policyReadyTask` MUST still be live (not clobbered by Gen 1's defer)!
                var policyWaitFinishedEarly = false
                let waitTask = Task { @MainActor in
                    await restartAgent.waitForPolicyReady()
                    return restartAgent.startupPolicyState
                }
                try? await Task.sleep(for: .milliseconds(30))
                if restartAgent.startupPolicyState.isReady {
                    policyWaitFinishedEarly = true
                }
                let midGen2Uninit = (restartAgent.startupPolicyState == .uninitialized && !restartAgent.sessionMonitor.isMonitoring)

                twoGate.releaseSecond()
                let waitedState = await waitTask.value
                await restartAgent.waitForStartupReady()
                let finalGen2Ready = (restartAgent.startupPolicyState == .ready(reauthPolicy: .enabled(seconds: 2700.0))
                    && restartAgent.sessionMonitor.isMonitoring
                    && restartAgent.hasInstalledWorkspaceObservers)
                restartAgent.stop()

                check(
                    "T21c Migration Failure Fail-Closed Even At reauthTimeout=0s + Rapid start->stop->start Generation Isolation",
                    stateAfterMigFail == .migrationFailed(failedItemCount: 1)
                        && !monitorAfterMigFail
                        && !wsAfterMigFail
                        && adjAfterMigFail == .lockedOut(reason: .system)
                        && stateAfterSettingsEdit == .migrationFailed(failedItemCount: 1)
                        && adjAfterSettingsEdit == .lockedOut(reason: .system)
                        && !policyWaitFinishedEarly
                        && midGen2Uninit
                        && waitedState == .ready(reauthPolicy: .enabled(seconds: 2700.0))
                        && finalGen2Ready,
                    "migFail=(\(stateAfterMigFail),mon:\(monitorAfterMigFail),adj:\(adjAfterMigFail)) afterEdit=(\(stateAfterSettingsEdit),\(adjAfterSettingsEdit)) gen2=(early:\(policyWaitFinishedEarly),mid:\(midGen2Uninit),waited:\(waitedState),final:\(finalGen2Ready))"
                )
            }

            // ---------------------------------------------------------------------
            await verifyLockoutRecovery(templateVault: tVault, escrowVault: eVault, calibrator: cal, userID: uid)
            await verifyMultiProfileFastUserSwitching(calibrator: cal)

            // T22 & T23: Explicit One-Time Legacy Keychain Migration & Pure Read-Only `--status` Path
            // (Uses shared `Tools/SharedTestSupport/InMemoryKeychainBackend.swift` — zero real Keychain I/O)
            // ---------------------------------------------------------------------

            // T22: Explicit one-time legacy Keychain migration, pure read-only load(), and fail-closed migration rollback.
            do {
                let migTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-kc-mig-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: migTmp) }
                let markerURL = migTmp.appendingPathComponent("keychain-dp-migration-v1.json")

                let kcBackend = InMemoryKeychainBackend()
                let lockoutService = KeychainLockoutStateStore.defaultService
                let lockoutAccount = KeychainLockoutStateStore.defaultAccount
                let escrowService = "ryo.RecognizeMe.test.mig.escrow"
                let escrowAccount = "escrow.v1"

                let authWall = Date(timeIntervalSince1970: 1_850_400_000)
                let dualClock = DualFakeClock(wall: authWall, monotonic: 60_000.0)
                let seededLockout = PersistedLockoutState(
                    consecutiveFailures: 0,
                    lockoutReason: nil,
                    lastManualAuthAtEpochSeconds: authWall.timeIntervalSince1970,
                    lastManualAuthMonotonicSeconds: 60_000.0,
                    loginSessionToken: "boot:BOOT-K1|audit:900"
                )
                let seededLockoutData = try! JSONEncoder().encode(seededLockout)
                kcBackend.seed(
                    service: lockoutService,
                    account: lockoutAccount,
                    data: seededLockoutData,
                    label: "RecognizeMe Lockout State",
                    dataProtection: false
                )
                kcBackend.seed(
                    service: escrowService,
                    account: escrowAccount,
                    data: Data("EscrowSecret123!".utf8),
                    label: "RecognizeMe Escrow",
                    dataProtection: false
                )

                let snapshotBeforeLoads = kcBackend.snapshot()
                let lockoutItemStore = RecognizeMeKeychainItemStore(
                    service: lockoutService,
                    account: lockoutAccount,
                    backend: kcBackend
                )
                let escrowItemStore = RecognizeMeKeychainItemStore(
                    service: escrowService,
                    account: escrowAccount,
                    backend: kcBackend
                )

                // 1. Plain load()/exists() on entitled DP build MUST NOT migrate or return unmigrated legacy items!
                let plainLoad = lockoutItemStore.load()
                let plainExists = lockoutItemStore.exists()
                let kcLockoutStore = KeychainLockoutStateStore(
                    service: lockoutService,
                    account: lockoutAccount,
                    enabled: true,
                    readOnly: false,
                    backend: kcBackend
                )
                let adjBeforeMigration = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: EscrowSecretVault(service: escrowService, account: escrowAccount, keychainBackend: kcBackend),
                    calibrator: cal,
                    lockoutStore: kcLockoutStore,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-K1|audit:900" }
                )
                let stateBeforeMigration = await adjBeforeMigration.syncState()
                let zeroWritesOnPlainLoad = (kcBackend.totalWriteOps == 0 && kcBackend.snapshot() == snapshotBeforeLoads)

                // 2. Migration failure modes MUST roll back cleanly -> DP stays empty, marker NOT created, gate fails closed!
                let targetServices = [lockoutService, escrowService]

                kcBackend.failDPUpsert = true
                let failUpsertOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: markerURL,
                    services: targetServices,
                    backend: kcBackend
                )
                let dpEmptyAfterUpsertFail = kcBackend.snapshot().dpItems.isEmpty
                kcBackend.failDPUpsert = false

                kcBackend.corruptDPVerifyRead = true
                let failVerifyOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: markerURL,
                    services: targetServices,
                    backend: kcBackend
                )
                let dpEmptyAfterVerifyFail = kcBackend.snapshot().dpItems.isEmpty
                kcBackend.corruptDPVerifyRead = false

                kcBackend.failLegacyDelete = true
                let failDeleteOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: markerURL,
                    services: targetServices,
                    backend: kcBackend
                )
                let dpEmptyAfterDeleteFail = kcBackend.snapshot().dpItems.isEmpty
                kcBackend.failLegacyDelete = false

                let markerAbsentAfterFailures = !RecognizeMeKeychainLegacyMigrator.hasCompletedMigration(markerFileURL: markerURL)
                let adjAfterFailedMig = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: EscrowSecretVault(service: escrowService, account: escrowAccount, keychainBackend: kcBackend),
                    calibrator: cal,
                    lockoutStore: kcLockoutStore,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-K1|audit:900" }
                )
                let stateAfterFailedMig = await adjAfterFailedMig.syncState()

                // 3. Explicit migration succeeds ONCE, writes 0600 marker, and moves items into DP Keychain!
                let successOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: markerURL,
                    services: targetServices,
                    backend: kcBackend
                )
                var markerStat = stat()
                let markerMode = (lstat(markerURL.path, &markerStat) == 0) ? (markerStat.st_mode & 0o777) : 0
                let postMigSnap = kcBackend.snapshot()

                // 4. Subsequent migration call returns `.alreadyCompleted` with ZERO Keychain operations!
                kcBackend.resetCounters()
                let repeatOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: markerURL,
                    services: targetServices,
                    backend: kcBackend
                )
                let zeroOpsOnRepeat = (kcBackend.totalOps == 0)

                // 5. Ordinary load() after migration reads cleanly from DP Keychain with ZERO writes!
                let loadedLockoutAfterMig = lockoutItemStore.load()
                let loadedEscrowAfterMig = escrowItemStore.load()
                let zeroWritesAfterMigLoad = (kcBackend.totalWriteOps == 0)

                let adjAfterMigration = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: EscrowSecretVault(service: escrowService, account: escrowAccount, keychainBackend: kcBackend),
                    calibrator: cal,
                    lockoutStore: kcLockoutStore,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-K1|audit:900" }
                )
                let stateAfterMigration = await adjAfterMigration.syncState()

                // 6. Unprofiled (`-34018`) binary skips migration without creating marker and reads legacy read-only!
                let unprofiledMarker = migTmp.appendingPathComponent("unprofiled-marker.json")
                let unprofiledBackend = InMemoryKeychainBackend()
                unprofiledBackend.simulateMissingEntitlement = true
                unprofiledBackend.seed(service: lockoutService, account: lockoutAccount, data: seededLockoutData, label: "Legacy", dataProtection: false)
                unprofiledBackend.resetCounters()
                let unprofiledMigOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: unprofiledMarker,
                    services: [lockoutService],
                    backend: unprofiledBackend
                )
                let unprofiledLoad = RecognizeMeKeychainItemStore(service: lockoutService, account: lockoutAccount, backend: unprofiledBackend).load()
                let unprofiledOK = (unprofiledMigOutcome == .skippedDataProtectionUnavailable
                    && !FileManager.default.fileExists(atPath: unprofiledMarker.path)
                    && unprofiledBackend.totalWriteOps == 0
                    && unprofiledLoad.status == errSecSuccess
                    && unprofiledLoad.data == seededLockoutData)

                // 7. Existing unreadable DP item MUST NOT delete healthy legacy backup!
                let corruptMarker = migTmp.appendingPathComponent("corrupt-dp-marker.json")
                let corruptBackend = InMemoryKeychainBackend()
                corruptBackend.seed(service: lockoutService, account: lockoutAccount, data: Data("corrupt".utf8), label: "DP", dataProtection: true)
                corruptBackend.seed(service: lockoutService, account: lockoutAccount, data: seededLockoutData, label: "Legacy", dataProtection: false)
                corruptBackend.failDPLoad = true
                let unreadableDPOutcome = RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                    markerFileURL: corruptMarker,
                    services: [lockoutService],
                    backend: corruptBackend
                )
                corruptBackend.failDPLoad = false
                let legacyPreservedWhenDPUnreadable = (unreadableDPOutcome == .failed(failedItemCount: 1)
                    && corruptBackend.snapshot().legacyItems.count == 1
                    && !RecognizeMeKeychainLegacyMigrator.hasCompletedMigration(markerFileURL: corruptMarker))

                // 8. Symlink marker file MUST be rejected by `hasCompletedMigration`!
                let symlinkMarker = migTmp.appendingPathComponent("symlink-marker.json")
                try? FileManager.default.createSymbolicLink(at: symlinkMarker, withDestinationURL: markerURL)
                let symlinkRejected = !RecognizeMeKeychainLegacyMigrator.hasCompletedMigration(markerFileURL: symlinkMarker)

                // 9. Concurrent `migrateOnceIfNeeded` calls serialize cleanly without losing items!
                let concMarker = migTmp.appendingPathComponent("concurrent-marker.json")
                let concBackend = InMemoryKeychainBackend()
                concBackend.seed(service: lockoutService, account: lockoutAccount, data: seededLockoutData, label: "Lockout", dataProtection: false)
                concBackend.seed(service: escrowService, account: escrowAccount, data: Data("ConcurrentSecret".utf8), label: "Escrow", dataProtection: false)
                let concOutcomes: [KeychainLegacyMigrationOutcome] = await withTaskGroup(of: KeychainLegacyMigrationOutcome.self) { group in
                    for _ in 0..<4 {
                        group.addTask {
                            RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                                markerFileURL: concMarker,
                                services: targetServices,
                                backend: concBackend
                            )
                        }
                    }
                    var results: [KeychainLegacyMigrationOutcome] = []
                    for await res in group { results.append(res) }
                    return results
                }
                let completedRuns = concOutcomes.filter { $0 == .completed(migratedItemCount: 2, cleanedStaleLegacyCount: 0) }.count
                let alreadyDoneRuns = concOutcomes.filter { $0 == .alreadyCompleted }.count
                let concurrentSerializationOK = (completedRuns == 1
                    && alreadyDoneRuns == 3
                    && concBackend.snapshot().dpItems.count == 2
                    && concBackend.snapshot().legacyItems.isEmpty)

                check(
                    "T22 Explicit One-Time Legacy Keychain Migration (Pure Read load(), Fail-Closed Rollback, Marker Idempotency, Symlink & Concurrency Safe)",
                    plainLoad.status == errSecItemNotFound
                        && plainLoad.data == nil
                        && !plainExists
                        && stateBeforeMigration == .lockedOut(reason: .reauthTimeout)
                        && zeroWritesOnPlainLoad
                        && failUpsertOutcome == .failed(failedItemCount: 2)
                        && dpEmptyAfterUpsertFail
                        && failVerifyOutcome == .failed(failedItemCount: 2)
                        && dpEmptyAfterVerifyFail
                        && failDeleteOutcome == .failed(failedItemCount: 2)
                        && dpEmptyAfterDeleteFail
                        && markerAbsentAfterFailures
                        && stateAfterFailedMig == .lockedOut(reason: .reauthTimeout)
                        && successOutcome == .completed(migratedItemCount: 2, cleanedStaleLegacyCount: 0)
                        && markerMode == 0o600
                        && postMigSnap.dpItems.count == 2
                        && postMigSnap.legacyItems.isEmpty
                        && repeatOutcome == .alreadyCompleted
                        && zeroOpsOnRepeat
                        && loadedLockoutAfterMig.status == errSecSuccess
                        && loadedEscrowAfterMig.status == errSecSuccess
                        && zeroWritesAfterMigLoad
                        && stateAfterMigration == .ready(enrolledUserCount: 1)
                        && unprofiledOK
                        && legacyPreservedWhenDPUnreadable
                        && symlinkRejected
                        && concurrentSerializationOK,
                    "plainLoad=\(plainLoad.status) failRollbacks=\(dpEmptyAfterUpsertFail && dpEmptyAfterVerifyFail && dpEmptyAfterDeleteFail) mig=\(successOutcome) repeat=\(repeatOutcome) zeroRepeatOps=\(zeroOpsOnRepeat) postState=\(stateAfterMigration) unprofiled=\(unprofiledOK) unreadableDP=\(legacyPreservedWhenDPUnreadable) symlink=\(symlinkRejected) conc=\(concurrentSerializationOK)"
                )
            }

            // T22b (Issue #22): Unprofiled macOS 27.3 Keychain unification, poisoned v1 marker cleanup,
            // agent cold-start & signed-in wake recovery, and dual-store vs single-store lookup diagnostics.
            do {
                let issue22Dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-issue22-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: issue22Dir) }
                try? FileManager.default.createDirectory(at: issue22Dir, withIntermediateDirectories: true)

                // 1. Entitlement inspection must classify unprofiled Developer ID entitlements (`app-sandbox=false`,
                //    `device.camera=true`) as NOT DP-entitled, and recognize `com.apple.application-identifier` /
                //    `application-identifier` / non-empty `keychain-access-groups` as DP-entitled.
                let bareDevIDEntitlements: [String: Any] = [
                    "com.apple.security.app-sandbox": false,
                    "com.apple.security.device.camera": true,
                ]
                let bareEntitled = SystemRecognizeMeKeychainBackend.hasDataProtectionKeychainEntitlement {
                    bareDevIDEntitlements[$0]
                }
                let appIDEntitled = SystemRecognizeMeKeychainBackend.hasDataProtectionKeychainEntitlement {
                    $0 == "com.apple.application-identifier" ? "963SN9ZCQ5.ryo.RecognizeMe" : nil
                }
                let accessGroupEntitled = SystemRecognizeMeKeychainBackend.hasDataProtectionKeychainEntitlement {
                    $0 == "keychain-access-groups" ? ["963SN9ZCQ5.ryo.RecognizeMe"] : nil
                }
                let emptyGroupEntitled = SystemRecognizeMeKeychainBackend.hasDataProtectionKeychainEntitlement {
                    $0 == "keychain-access-groups" ? ["   "] : nil
                }

                // 2. SystemRecognizeMeKeychainBackend initialized without DP entitlement must immediately
                //    short-circuit DP reads/exists to `errSecMissingEntitlement` (zero DP IPC) and never poison
                //    `cachedDataProtectionSupport` to `true` on `-25300` (`errSecItemNotFound`).
                let unentitledSystemBackend = SystemRecognizeMeKeychainBackend(hasDataProtectionEntitlement: false)
                let unentitledShortCircuitsDP = !unentitledSystemBackend.shouldTryDataProtectionKeychain
                    && !unentitledSystemBackend.isDataProtectionAvailableOnProcess
                    && unentitledSystemBackend.loadData(service: "test.svc", account: "test.acct", dataProtection: true).status == errSecMissingEntitlement
                    && unentitledSystemBackend.exists(service: "test.svc", account: "test.acct", dataProtection: true) == errSecMissingEntitlement

                let entitledProbeBackend = SystemRecognizeMeKeychainBackend(hasDataProtectionEntitlement: true)
                entitledProbeBackend.recordDataProtectionProbeStatus(errSecItemNotFound)
                // `-25300` must NOT permanently lock DP support to `true`; a subsequent `-34018` still disables DP.
                let notFoundDidNotDisable = entitledProbeBackend.shouldTryDataProtectionKeychain
                entitledProbeBackend.recordDataProtectionProbeStatus(errSecMissingEntitlement)
                let missingEntDisablesAfterNotFound = !entitledProbeBackend.shouldTryDataProtectionKeychain

                // 3. Legacy-only login Keychain enrollment + poisoned v1 migration marker + agent cold start + wake.
                let unprofiledBackend = InMemoryKeychainBackend()
                unprofiledBackend.simulateUnentitledProcess = true

                let vaultDir22 = issue22Dir.appendingPathComponent("Vault", isDirectory: true)
                let markerURL22 = issue22Dir.appendingPathComponent("keychain-dp-migration-v1.json")
                let logURL22 = issue22Dir.appendingPathComponent("agent-events.jsonl")

                // Write a poisoned schemaVersion=1 marker (matching what v1.7.1 could write on an unprofiled Mac).
                let poisonedV1Marker = KeychainMigrationMarkerRecord(
                    schemaVersion: 1,
                    completedAtISO8601: "2026-12-14T17:18:00Z",
                    migratedItemCount: 0,
                    cleanedStaleLegacyCount: 0
                )
                let poisonedMarkerData = try! JSONEncoder().encode(poisonedV1Marker)
                try? RecognizeMeSecureFileIO.writePrivateAtomic(poisonedMarkerData, to: markerURL22)
                let v1MarkerNotTrusted = !RecognizeMeKeychainLegacyMigrator.hasCompletedMigration(markerFileURL: markerURL22)

                let enrolledUser22 = UUID()
                let keyService22 = "ryo.RecognizeMe.test.issue22.template-key"
                let escrowService22 = "ryo.RecognizeMe.test.issue22.escrow"
                let lockoutService22 = "ryo.RecognizeMe.test.issue22.lockout"
                let templateVault22 = TemplateVault(
                    vaultDirectoryURL: vaultDir22,
                    keychainService: keyService22,
                    keyStore: KeychainEnrollmentKeyStore(backend: unprofiledBackend)
                )
                let escrowVault22 = EscrowSecretVault(
                    service: escrowService22,
                    account: "escrow.v1",
                    keychainBackend: unprofiledBackend
                )
                let lockoutStore22 = KeychainLockoutStateStore(
                    service: lockoutService22,
                    account: "lockout.v1",
                    enabled: true,
                    readOnly: false,
                    backend: unprofiledBackend
                )

                var sampleVec22 = [Float](repeating: 0.0, count: FacePrintOutput.embeddingDimension)
                sampleVec22[0] = 1.0
                let enrollSample22 = EnrollmentFeatureSample(
                    direction: .center,
                    embedding: sampleVec22,
                    rawQualityScore: 0.95,
                    captureQuality: 0.95,
                    detectionConfidence: 0.99
                )
                _ = try! templateVault22.aggregateAndSaveTemplate(
                    userID: enrolledUser22,
                    samples: [enrollSample22],
                    providerID: "issue22-fixture",
                    usedFewerAngles: true
                )
                try! escrowVault22.storeSecret(Data("Issue22Secret!".utf8), label: "Issue22 Escrow")
                try! lockoutStore22.save(PersistedLockoutState(consecutiveFailures: 0, lockoutReason: nil))

                // Confirm items live strictly in legacy login Keychain (DP slot is completely empty).
                let snapAfterEnroll22 = unprofiledBackend.snapshot()
                let storedOnlyInLegacy = snapAfterEnroll22.dpItems.isEmpty && snapAfterEnroll22.legacyItems.count == 3

                // Simulate fresh process cold start with zero prior writes!
                unprofiledBackend.resetCounters()
                let lockedState22 = Mutex<Bool>(false)
                let sessionMonitor22 = LockScreenSessionMonitor(
                    deferInitialQuery: true,
                    sessionLockedProvider: { lockedState22.withLock { $0 } },
                    lockUIShowingProvider: { lockedState22.withLock { $0 } },
                    screenSaverRunningProvider: { false }
                )
                let coldAdjudicator22 = UnlockAdjudicator(
                    templateVault: templateVault22,
                    escrowVault: escrowVault22,
                    calibrator: cal,
                    lockoutStore: lockoutStore22
                )
                let coldAgent22 = LockScreenUnlockAgent(
                    configuration: LockScreenUnlockAgentConfiguration(
                        attachToCGSSpace: false,
                        startIslandController: false,
                        publishSystemStatusSnapshots: false,
                        muteAudio: true,
                        eventLogURL: logURL22
                    ),
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 0.0),
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: coldAdjudicator22),
                    externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: unprofiledBackend),
                    sessionMonitor: sessionMonitor22,
                    legacyKeychainMigrationHandler: {
                        RecognizeMeKeychainLegacyMigrator.migrateOnceIfNeeded(
                            markerFileURL: markerURL22,
                            services: [keyService22, escrowService22, lockoutService22],
                            backend: unprofiledBackend
                        )
                    }
                )
                coldAgent22.start()
                await coldAgent22.waitForStartupReady()
                let coldStartReady = (coldAgent22.readinessState == .ready(enrolledUserCount: 1)
                    && coldAgent22.vaultLoadFailure == nil
                    && coldAgent22.hasEscrowedSecret
                    && !FileManager.default.fileExists(atPath: markerURL22.path)
                    && unprofiledBackend.totalWriteOps == 0)

                // Simulate already signed-in session sleep -> wake refresh without any password unlock write!
                lockedState22.withLock { $0 = true }
                sessionMonitor22.recalibrateForWake()
                await coldAgent22.refreshReadinessState(retryUnavailable: true)
                let wakeReadinessOK = (coldAgent22.readinessState == .ready(enrolledUserCount: 1)
                    && coldAgent22.vaultLoadFailure == nil
                    && coldAgent22.hasEscrowedSecret
                    && unprofiledBackend.totalWriteOps == 0)
                coldAgent22.stop()

                // 4. Genuine missing item MUST still fail closed AND diagnostic tokens must distinguish
                //    "both stores checked and truly absent" vs "checked only one store and missed".
                let orphanUser22 = UUID()
                let orphanFile22 = templateVault22.staticTemplateFileURL(for: orphanUser22)
                try? Data([0xAA, 0xBB, 0xCC]).write(to: orphanFile22, options: .atomic)
                defer { try? FileManager.default.removeItem(at: orphanFile22) }

                var bothAbsentFailure: VaultLoadFailure?
                do { _ = try templateVault22.loadAllUserRecords() }
                catch { bothAbsentFailure = error }
                let bothAbsentDiagOK = (bothAbsentFailure?.code == Int(errSecItemNotFound)
                    && bothAbsentFailure?.keychainLookup == .checkedBothStoresAbsent(
                        dpStatus: errSecMissingEntitlement,
                        legacyStatus: errSecItemNotFound
                    )
                    && (bothAbsentFailure?.diagnostic.contains("keychainLookup=both_stores_absent(dp=-34018,legacy=-25300)") ?? false))

                // Entitled DP build missing DP key while unmigrated legacy key exists -> fail closed AND
                // report `single_store_missed(queried=dp,alt=legacy_present_unmigrated)`!
                let entitledBackend22 = InMemoryKeychainBackend()
                let singleStoreVault22 = TemplateVault(
                    vaultDirectoryURL: vaultDir22,
                    keychainService: keyService22,
                    keyStore: KeychainEnrollmentKeyStore(backend: entitledBackend22)
                )
                // Seed the real template key ONLY in legacy slot (simulating unmigrated entitled build).
                if let legacyKey = snapAfterEnroll22.legacyItems[InMemoryKeychainBackend.Key(
                    service: keyService22,
                    account: "template.static.\(enrolledUser22.uuidString)"
                )] {
                    entitledBackend22.seed(
                        service: keyService22,
                        account: "template.static.\(enrolledUser22.uuidString)",
                        data: legacyKey.data,
                        label: legacyKey.label,
                        dataProtection: false
                    )
                }
                try? FileManager.default.removeItem(at: orphanFile22)
                var singleStoreMissFailure: VaultLoadFailure?
                do { _ = try singleStoreVault22.loadAllUserRecords() }
                catch { singleStoreMissFailure = error }
                let singleStoreDiagOK = (singleStoreMissFailure?.code == Int(errSecItemNotFound)
                    && singleStoreMissFailure?.keychainLookup == .checkedSingleStoreMissed(
                        queriedStore: "dp",
                        alternateStoreState: "legacy_present_unmigrated"
                    )
                    && (singleStoreMissFailure?.diagnostic.contains("keychainLookup=single_store_missed(queried=dp,alt=legacy_present_unmigrated)") ?? false))

                // Entitled DP build with item absent in BOTH DP and legacy -> `both_stores_absent(dp=-25300,legacy=-25300)`!
                let emptyEntitledBackend22 = InMemoryKeychainBackend()
                let emptyEntitledVault22 = TemplateVault(
                    vaultDirectoryURL: vaultDir22,
                    keychainService: keyService22,
                    keyStore: KeychainEnrollmentKeyStore(backend: emptyEntitledBackend22)
                )
                var entitledBothAbsentFailure: VaultLoadFailure?
                do { _ = try emptyEntitledVault22.loadAllUserRecords() }
                catch { entitledBothAbsentFailure = error }
                let entitledBothAbsentDiagOK = (entitledBothAbsentFailure?.code == Int(errSecItemNotFound)
                    && entitledBothAbsentFailure?.keychainLookup == .checkedBothStoresAbsent(
                        dpStatus: errSecItemNotFound,
                        legacyStatus: errSecItemNotFound
                    )
                    && (entitledBothAbsentFailure?.diagnostic.contains("keychainLookup=both_stores_absent(dp=-25300,legacy=-25300)") ?? false))

                check(
                    "T22b Issue #22 Unprofiled Keychain Unification, Cold-Start/Wake Read, Poisoned v1 Marker Cleanup & Lookup Scope Diagnostics",
                    !bareEntitled
                        && appIDEntitled
                        && accessGroupEntitled
                        && !emptyGroupEntitled
                        && unentitledShortCircuitsDP
                        && notFoundDidNotDisable
                        && missingEntDisablesAfterNotFound
                        && v1MarkerNotTrusted
                        && storedOnlyInLegacy
                        && coldStartReady
                        && wakeReadinessOK
                        && bothAbsentDiagOK
                        && singleStoreDiagOK
                        && entitledBothAbsentDiagOK,
                    "entitlements=(\(!bareEntitled),\(appIDEntitled),\(accessGroupEntitled),\(!emptyGroupEntitled)) shortCircuit=\(unentitledShortCircuitsDP) probeCache=\(notFoundDidNotDisable && missingEntDisablesAfterNotFound) v1Rejected=\(v1MarkerNotTrusted) legacyOnly=\(storedOnlyInLegacy) coldStart=\(coldStartReady) wake=\(wakeReadinessOK) bothAbsent=\(bothAbsentDiagOK) singleMiss=\(singleStoreDiagOK) entBothAbsent=\(entitledBothAbsentDiagOK)"
                )
            }

            // T23: Pure read-only `--status` / audit path performs ZERO Keychain writes & ZERO disk writes even across differing SSH/audit sessions.
            do {
                let statusTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-status-ro-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: statusTmp) }

                let roBackend = InMemoryKeychainBackend()
                let lockoutService = KeychainLockoutStateStore.defaultService
                let lockoutAccount = KeychainLockoutStateStore.defaultAccount
                let escrowService = "ryo.RecognizeMe.test.ro.escrow"
                let escrowAccount = "escrow.v1"
                let templateKeyService = "ryo.RecognizeMe.test.ro.template-key"

                let roVault = TemplateVault(
                    vaultDirectoryURL: statusTmp,
                    keychainService: templateKeyService,
                    keyStore: KeychainEnrollmentKeyStore(backend: roBackend)
                )
                let roEscrow = EscrowSecretVault(
                    service: escrowService,
                    account: escrowAccount,
                    keychainBackend: roBackend
                )
                try? roEscrow.storeSecret(Data("StatusTestSecret".utf8), label: "RO Test Escrow")

                // Enroll one static template + seed an unmigrated legacy v1.1 `_original.enc` file for a 2nd user
                // AND seed an unmigrated legacy file-Keychain item!
                let authWall = Date(timeIntervalSince1970: 1_850_500_000)
                let dualClock = DualFakeClock(wall: authWall, monotonic: 70_000.0)
                let guiStore = KeychainLockoutStateStore(
                    service: lockoutService,
                    account: lockoutAccount,
                    enabled: true,
                    readOnly: false,
                    backend: roBackend
                )
                let guiAdj = UnlockAdjudicator(
                    templateVault: roVault,
                    escrowVault: roEscrow,
                    calibrator: cal,
                    lockoutStore: guiStore,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-GUI|audit:100022" }
                )
                _ = try? await guiAdj.registerEnrolledTemplate(
                    userID: uid,
                    samples: [
                        EnrollmentFeatureSample(
                            direction: .center,
                            embedding: enrolledVec,
                            rawQualityScore: 0.9,
                            captureQuality: 0.9,
                            detectionConfidence: 0.98
                        )
                    ],
                    providerID: "test",
                    usedFewerAngles: true,
                    faceRole: .primary
                )
                await guiAdj.resetLockoutAfterPasscodeAuth()

                // Plant an unmigrated legacy file-Keychain item + an unmigrated legacy v1.1 template file.
                let unmigratedUserID = UUID()
                roBackend.seed(
                    service: "ryo.RecognizeMe.adjudicator.lockout",
                    account: "stale.legacy.item",
                    data: Data("stale".utf8),
                    label: "Stale",
                    dataProtection: false
                )
                let legacyFileURL = statusTmp.appendingPathComponent("template_\(unmigratedUserID.uuidString)_original.enc")
                try? Data("dummy-legacy-ciphertext".utf8).write(to: legacyFileURL)

                // Advance 10 min (600s -> 2100s remaining in GUI session).
                dualClock.advanceBoth(by: 600.0)

                // Snapshot EVERYTHING before running read-only `--status` inspections!
                let snapshotBefore = roBackend.snapshot()
                let filesBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: statusTmp.path)) ?? [])
                roBackend.resetCounters()

                // 1. Read-only `--status` in SAME GUI session.
                let statusSameGUI = UnlockAdjudicator(
                    templateVault: roVault,
                    escrowVault: roEscrow,
                    calibrator: cal,
                    lockoutStore: KeychainLockoutStateStore(
                        service: lockoutService,
                        account: lockoutAccount,
                        enabled: true,
                        readOnly: true,
                        backend: roBackend
                    ),
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-GUI|audit:100022" },
                    readOnly: true
                )
                await statusSameGUI.updateRuntimePolicy(
                    maxConsecutiveFailures: 5,
                    templateEvolutionEnabled: true,
                    reauthTimeoutSeconds: 2700.0
                )
                let summarySameGUI = await statusSameGUI.readinessSummary()

                // 2. Read-only `--status` in SSH session (`loginSessionToken == nil`).
                let statusSSHTokenNil = UnlockAdjudicator(
                    templateVault: roVault,
                    escrowVault: roEscrow,
                    calibrator: cal,
                    lockoutStore: KeychainLockoutStateStore(
                        service: lockoutService,
                        account: lockoutAccount,
                        enabled: true,
                        readOnly: true,
                        backend: roBackend
                    ),
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { nil },
                    readOnly: true
                )
                await statusSSHTokenNil.updateRuntimePolicy(
                    maxConsecutiveFailures: 5,
                    templateEvolutionEnabled: true,
                    reauthTimeoutSeconds: 2700.0
                )
                let summarySSHTokenNil = await statusSSHTokenNil.readinessSummary()

                // 3. Read-only `--status` in a DIFFERENT audit session (`audit:999999`) — must NOT overwrite watermark!
                let statusDifferentAudit = UnlockAdjudicator(
                    templateVault: roVault,
                    escrowVault: roEscrow,
                    calibrator: cal,
                    lockoutStore: KeychainLockoutStateStore(
                        service: lockoutService,
                        account: lockoutAccount,
                        enabled: true,
                        readOnly: true,
                        backend: roBackend
                    ),
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-GUI|audit:999999" },
                    readOnly: true
                )
                await statusDifferentAudit.updateRuntimePolicy(
                    maxConsecutiveFailures: 5,
                    templateEvolutionEnabled: true,
                    reauthTimeoutSeconds: 2700.0
                )
                let summaryDiffAudit = await statusDifferentAudit.readinessSummary()
                // Even if ANY mutator is called on a read-only adjudicator, ZERO writes may occur!
                await statusDifferentAudit.recordManualAuthWatermark()
                await statusDifferentAudit.resetLockoutAfterPasscodeAuth()
                await statusDifferentAudit.clearPersistedLockoutState()
                _ = await statusDifferentAudit.purgeExpiredDynamicObservations()
                await statusDifferentAudit.clearEscrowedSecret()
                await statusDifferentAudit.removeEnrolledTemplate(userID: uid)

                var roStoreThrew = false
                do { try await statusDifferentAudit.storeEscrowedSecret(Data("Bad".utf8)) }
                catch AdjudicatorError.readOnlyMode { roStoreThrew = true }
                catch {}

                var roEnrollThrew = false
                do {
                    _ = try await statusDifferentAudit.registerEnrolledTemplate(
                        userID: UUID(),
                        samples: [EnrollmentFeatureSample(direction: .center, embedding: enrolledVec, rawQualityScore: 0.9, captureQuality: 0.9, detectionConfidence: 0.98)],
                        providerID: "test",
                        usedFewerAngles: true
                    )
                } catch AdjudicatorError.readOnlyMode { roEnrollThrew = true }
                catch {}

                var roResetDynThrew = false
                do { _ = try await statusDifferentAudit.resetDynamicObservations(userID: uid) }
                catch AdjudicatorError.readOnlyMode { roResetDynThrew = true }
                catch {}

                var roBeginThrew = false
                do { try await statusDifferentAudit.beginAuthenticationOperation(operationID: UUID()) }
                catch AdjudicatorError.readOnlyMode { roBeginThrew = true }
                catch {}

                let roConfirm = await statusDifferentAudit.confirmPendingUpdateWindow()
                let roCommit = await statusDifferentAudit.commitTemplateEvolutionUpdate(
                    operationID: UUID(),
                    receipt: UnlockAuthorizationReceipt(receiptID: UUID(), operationID: UUID(), userID: uid, issuedAt: authWall, issuedAtMonotonicSeconds: 70_600.0, escrowKeyTag: roEscrow.escrowKeyTag),
                    dualVerdictAgreed: true,
                    discreteConfidence: .certain,
                    antiSpoofingVerified: true
                )
                let allROMutatorsBlocked = (roStoreThrew
                    && roEnrollThrew
                    && roResetDynThrew
                    && roBeginThrew
                    && roConfirm == .discarded(reason: "read_only_mode")
                    && roCommit == .skipped(reason: "read_only_mode"))

                let snapshotAfter = roBackend.snapshot()
                let filesAfter = Set((try? FileManager.default.contentsOfDirectory(atPath: statusTmp.path)) ?? [])
                let writeOpsDuringStatus = roBackend.totalWriteOps

                // Confirm real GUI agent reloading after all `--status` calls still sees intact original watermark!
                let guiReloaded = UnlockAdjudicator(
                    templateVault: roVault,
                    escrowVault: roEscrow,
                    calibrator: cal,
                    lockoutStore: guiStore,
                    reauthTimeoutSeconds: 2700.0,
                    nowProvider: { dualClock.wallNow() },
                    monotonicNowProvider: { dualClock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-GUI|audit:100022" }
                )
                let guiStateAfterStatus = await guiReloaded.syncState()
                let guiRemAfterStatus = await guiReloaded.reauthWindowRemainingSeconds()

                check(
                    "T23 Pure Read-Only --status / Audit Path Performs ZERO Keychain Writes & ZERO Vault Writes Across All Sessions",
                    writeOpsDuringStatus == 0
                        && snapshotAfter == snapshotBefore
                        && filesAfter == filesBefore
                        && allROMutatorsBlocked
                        && summarySameGUI.readinessState == .vaultUnavailable
                        && summarySameGUI.reauthRemainingSeconds == 2100.0
                        && summarySSHTokenNil.readinessState == .vaultUnavailable
                        && summarySSHTokenNil.reauthRemainingSeconds == 2100.0
                        && summaryDiffAudit.readinessState == .lockedOut(reason: .reauthTimeout)
                        && guiStateAfterStatus == .vaultUnavailable
                        && guiRemAfterStatus == 2100.0,
                    "writes=\(writeOpsDuringStatus) snapEq=\(snapshotAfter == snapshotBefore) filesEq=\(filesAfter == filesBefore) roBlocked=\(allROMutatorsBlocked) sameGUI=\(summarySameGUI.readinessState) ssh=\(summarySSHTokenNil.readinessState) diffAudit=\(summaryDiffAudit.readinessState) guiAfter=\(guiStateAfterStatus)"
                )
                // Remove only the synthetic corrupt record, then verify the original GUI watermark and healthy face.
                try? FileManager.default.removeItem(at: legacyFileURL)
                let repairedStatus = await statusSameGUI.readinessSummary(retryUnavailable: true)
                let repairedGUI = await guiReloaded.readinessSummary(retryUnavailable: true)
                check("T23b intact enrollment and reauthentication anchors survive a vault read failure",
                      repairedStatus.readinessState == .ready(enrolledUserCount: 1)
                          && repairedGUI.readinessState == .ready(enrolledUserCount: 1)
                          && repairedStatus.reauthRemainingSeconds == 2100 && repairedGUI.reauthRemainingSeconds == 2100
                          && roBackend.totalWriteOps == writeOpsDuringStatus)
            }

            // ---------------------------------------------------------------------
            // T24 (Item 13): Unlocked External Camera Approval Revocation Writes
            //   Sanitized Audit Event to `agent-events.jsonl` (Zero Real Keychain)
            // ---------------------------------------------------------------------
            do {
                let auditTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-ext-revoke-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: auditTmp) }
                let eventLogURL = auditTmp.appendingPathComponent("agent-events.jsonl")

                let mockApprovalKC = InMemoryKeychainBackend()
                let mockApprovalStore = ExternalCameraApprovalStore(keychainBackend: mockApprovalKC)
                let seededIdentity = CameraDeviceIdentity(
                    uniqueID: "RAW-USB-SERIAL-SECRET-998877",
                    localizedName: "Logitech C920",
                    manufacturer: "Logitech",
                    modelID: "UVC Camera C920",
                    source: .external
                )
                let seededRecord = ExternalCameraApprovalRecord(identity: seededIdentity)
                try! mockApprovalStore.save(seededRecord)

                let revokeAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: InMemoryLockoutStore(),
                    reauthPolicy: .disabled,
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-EXT|audit:901" }
                )
                let revokeAgent = LockScreenUnlockAgent(
                    configuration: LockScreenUnlockAgentConfiguration(
                        attachToCGSSpace: false,
                        startIslandController: false,
                        publishSystemStatusSnapshots: false,
                        muteAudio: true,
                        maxFailedAttempts: 5,
                        attemptTimeoutSeconds: 120.0,
                        reauthTimeoutSeconds: 0.0,
                        eventLogURL: eventLogURL
                    ),
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 0.0),
                    preserveConfigurationLimits: true,
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: revokeAdj),
                    externalCameraApprovalStore: mockApprovalStore,
                    sessionMonitor: LockScreenSessionMonitor(
                        deferInitialQuery: true,
                        sessionLockedProvider: { false },
                        lockUIShowingProvider: { false },
                        screenSaverRunningProvider: { false }
                    ),
                    legacyKeychainMigrationHandler: { .alreadyCompleted }
                )

                await revokeAgent.refreshReadinessState()
                let loadedBeforeRevoke = (revokeAgent.externalCameraApprovalRecord == seededRecord)
                let revokeOK = await revokeAgent.revokeExternalCameraApproval()
                let clearedInMemory = (revokeAgent.externalCameraApprovalRecord == nil)
                let clearedInMockKC = ((try? mockApprovalStore.load()) == nil)

                // Wait briefly for asynchronous JSONL appender queue flush.
                var logText = ""
                for _ in 0..<40 {
                    if let content = try? String(contentsOf: eventLogURL, encoding: .utf8),
                       content.contains("external_camera_approval_revoked") {
                        logText = content
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }

                let hasRevokeEvent = logText.contains("\"event\":\"external_camera_approval_revoked\"")
                let hasUnlockedNoYield = logText.contains("state=unlocked yielded=false")
                let hasSanitizedMeta = logText.contains("revokedModelID=\(seededRecord.sanitizedModelID)")
                    && logText.contains("revokedUidHash=\(seededRecord.uniqueIDAuditHash)")
                let noRawUIDLeak = !logText.contains(seededIdentity.uniqueID)
                let noFalseSourceExternal = !logText.contains("source=external")

                // Also verify locked non-scanning revocation logs `state=locked` (never `state=unlocked`)
                // and startup pre-loads `externalCameraApprovalRecord` before lock-screen monitoring starts.
                try! mockApprovalStore.save(seededRecord)
                let lockedLogURL = auditTmp.appendingPathComponent("locked-revoke-events.jsonl")
                let lockedAgent = LockScreenUnlockAgent(
                    configuration: LockScreenUnlockAgentConfiguration(
                        attachToCGSSpace: false,
                        startIslandController: false,
                        publishSystemStatusSnapshots: false,
                        muteAudio: true,
                        maxFailedAttempts: 5,
                        attemptTimeoutSeconds: 120.0,
                        reauthTimeoutSeconds: 0.0,
                        eventLogURL: lockedLogURL
                    ),
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 0.0),
                    preserveConfigurationLimits: true,
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: revokeAdj),
                    externalCameraApprovalStore: mockApprovalStore,
                    sessionMonitor: LockScreenSessionMonitor(
                        deferInitialQuery: true,
                        sessionLockedProvider: { true },
                        lockUIShowingProvider: { true },
                        screenSaverRunningProvider: { false }
                    ),
                    legacyKeychainMigrationHandler: { .alreadyCompleted }
                )
                lockedAgent.start()
                await lockedAgent.waitForStartupReady()
                let startupPreloadedApproval = (lockedAgent.externalCameraApprovalRecord == seededRecord)
                let lockedRevokeOK = await lockedAgent.revokeExternalCameraApproval()
                lockedAgent.stop()

                var lockedLogText = ""
                for _ in 0..<40 {
                    if let content = try? String(contentsOf: lockedLogURL, encoding: .utf8),
                       content.contains("external_camera_approval_revoked") {
                        lockedLogText = content
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let lockedLogsStateLocked = lockedLogText.contains("state=locked yielded=false")
                    && !lockedLogText.contains("state=unlocked")

                check(
                    "T24 Unlocked & Locked-Non-Scanning External Camera Revocation Write Accurate Sanitized Audit Events",
                    loadedBeforeRevoke
                        && revokeOK
                        && clearedInMemory
                        && clearedInMockKC
                        && hasRevokeEvent
                        && hasUnlockedNoYield
                        && hasSanitizedMeta
                        && noRawUIDLeak
                        && noFalseSourceExternal
                        && startupPreloadedApproval
                        && lockedRevokeOK
                        && lockedLogsStateLocked,
                    "loaded=\(loadedBeforeRevoke) ok=\(revokeOK) cleared=(\(clearedInMemory),\(clearedInMockKC)) event=\(hasRevokeEvent) unlocked=\(hasUnlockedNoYield) meta=\(hasSanitizedMeta) noRawUID=\(noRawUIDLeak) noFalseExt=\(noFalseSourceExternal) startupPreload=\(startupPreloadedApproval) lockedState=\(lockedLogsStateLocked)"
                )
            }

            // ---------------------------------------------------------------------
            // T25 (Items 5, 7, 9, 11, 17): Real `CaptureCoordinator` External Camera
            //   Fewer-Angles Approval Persistence, Keychain Failure Template Rollback,
            //   and Confirmation Disconnect -> `.noCameraDetected` Without 470 ms Wait
            // ---------------------------------------------------------------------
            do {
                nonisolated final class StubEnrollmentConsumer: FaceEnrollmentSampleConsumer, Sendable {
                    func consumeEnrollmentBatch(_ batch: EnrollmentSampleBatch) async -> Bool {
                        true
                    }
                }
                let coordTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-coord-ext-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: coordTmp) }

                let coordVault = TemplateVault(
                    vaultDirectoryURL: coordTmp.appendingPathComponent("vault", isDirectory: true),
                    keychainService: "ryo.RecognizeMe.test.coord.vault",
                    keyStore: InMemoryTestKeyStore()
                )
                let coordKeychain = InMemoryKeychainBackend()
                let coordEscrow = EscrowSecretVault(
                    service: "ryo.RecognizeMe.test.coord.escrow",
                    account: "escrow",
                    keychainBackend: coordKeychain
                )
                try! coordEscrow.storeSecret(Data("coord-pw".utf8))
                let coordAdj = UnlockAdjudicator(
                    templateVault: coordVault,
                    escrowVault: coordEscrow,
                    calibrator: cal,
                    lockoutStore: InMemoryLockoutStore(),
                    reauthPolicy: .disabled,
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-COORD|audit:902" }
                )
                let coordRuntime = RecognitionPipelineRuntime(adjudicator: coordAdj)
                let extIdentity = CameraDeviceIdentity(
                    uniqueID: "USB-FEWER-ANGLES-01",
                    localizedName: "Elgato Facecam",
                    manufacturer: "Corsair",
                    modelID: "Elgato Facecam MK.2",
                    source: .external
                )

                // 25a (Item 5 & Item 17): 60 s cardinal timeout -> Continue with Fewer Angles -> Keychain approval persisted + direct refresh callback.
                let fewerAnglesKC = InMemoryKeychainBackend()
                let fewerAnglesStore = ExternalCameraApprovalStore(keychainBackend: fewerAnglesKC)
                var refreshCallbacks = 0
                let stubConsumer = StubEnrollmentConsumer()
                let engine = FaceCaptureEngine(configuration: .defaultMac, sampleConsumer: stubConsumer)
                let coordinator = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: coordRuntime,
                    externalCameraApprovalStore: fewerAnglesStore,
                    sampleConsumer: stubConsumer,
                    captureEngine: engine,
                    onStatusRefreshNeeded: {
                        refreshCallbacks += 1
                    }
                )
                let runID = coordinator.activeRunID
                let confirmTask = Task { @MainActor in
                    await coordinator.confirmExternalCameraUse(extIdentity)
                }
                await Task.yield()
                coordinator.approveExternalCameraUse()
                let confirmResult = await confirmTask.value
                coordinator.handleEngineEvent(.cameraSelected(extIdentity), runID: runID)
                coordinator.handleEngineEvent(
                    .cardinalTimeoutReached(collectedSampleCount: 10, filledCardinalCount: 2),
                    runID: runID
                )
                await Task.yield()
                let consentSurvivedTimeout = (coordinator.externalCameraConsentFlow.approvalIdentity(enrollmentSucceeded: true) == extIdentity)
                let reachedTimeoutStep = (coordinator.step == .cardinalTimeout)

                // Click "Continue with Fewer Angles": triggers `engine.forceComplete()` -> `.enrollmentCompleted(usedFewerAngles: true)` -> saves approval!
                coordinator.continueWithFewerAngles()
                var persistedAfterFewerAngles: ExternalCameraApprovalRecord? = nil
                for _ in 0..<60 {
                    if let rec = try? fewerAnglesStore.load() {
                        persistedAfterFewerAngles = rec
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let fewerAnglesOK = confirmResult
                    && consentSurvivedTimeout
                    && reachedTimeoutStep
                    && persistedAfterFewerAngles?.matchIdentity == extIdentity.matchIdentity
                    && refreshCallbacks >= 1
                coordinator.shutdown()

                // 25b (Items 7 & 9): Confirmation disconnect lands immediately on `.failed(.noCameraDetected)` without 470 ms notch retract wait.
                let discStore = ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend())
                let discCoord = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: coordRuntime,
                    externalCameraApprovalStore: discStore,
                    sampleConsumer: stubConsumer
                )
                let discRunID = discCoord.activeRunID
                let discConfirmTask = Task { @MainActor in
                    await discCoord.confirmExternalCameraUse(extIdentity)
                }
                await Task.yield()
                let tBeforeDisconnect = CACurrentMediaTime()
                discCoord.handleEngineEvent(.externalCameraDisconnected, runID: discRunID)
                let disconnectElapsedMs = (CACurrentMediaTime() - tBeforeDisconnect) * 1000.0
                let discAccepted = await discConfirmTask.value
                let disconnectOK = (!discAccepted
                    && discCoord.step == .failed(.noCameraDetected)
                    && disconnectElapsedMs < 100.0
                    && ((try? discStore.load()) == nil))
                discCoord.shutdown()

                // 25b2: Pre-confirmation disconnect while `step == .capturing` must also land cleanly on
                // `.failed(.noCameraDetected)` (never hang on the waiting screen), and cancelling a task
                // awaiting `confirmExternalCameraUse` must cleanly resume `false`.
                let preDiscCoord = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: coordRuntime,
                    externalCameraApprovalStore: discStore,
                    sampleConsumer: stubConsumer
                )
                preDiscCoord.handleEngineEvent(.externalCameraDisconnected, runID: preDiscCoord.activeRunID)
                let preDisconnectOK = (preDiscCoord.step == .failed(.noCameraDetected))
                preDiscCoord.shutdown()

                let cancelCoord = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: coordRuntime,
                    externalCameraApprovalStore: discStore,
                    sampleConsumer: stubConsumer
                )
                let cancelledConfirmTask = Task { @MainActor in
                    await cancelCoord.confirmExternalCameraUse(extIdentity)
                }
                await Task.yield()
                cancelledConfirmTask.cancel()
                let cancelTaskResult = await cancelledConfirmTask.value
                let cancelTaskOK = (!cancelTaskResult)
                cancelCoord.shutdown()

                // 25c (Item 11): Keychain approval write failure rolls back BOTH new enrollment AND replacement enrollment.
                let failKC = InMemoryKeychainBackend()
                failKC.failDPUpsert = true
                let failStore = ExternalCameraApprovalStore(keychainBackend: failKC)
                let failCoord = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: coordRuntime,
                    externalCameraApprovalStore: failStore,
                    sampleConsumer: stubConsumer
                )
                let freshUserID = UUID()
                let vecNew = (0..<512).map { $0 == 1 ? Float(1.0) : Float(0.0) }
                _ = try! await coordAdj.registerEnrolledTemplate(
                    userID: freshUserID,
                    samples: [EnrollmentFeatureSample(direction: .center, embedding: vecNew, rawQualityScore: 0.9, captureQuality: 0.9, detectionConfidence: 0.98)],
                    providerID: "test",
                    usedFewerAngles: false
                )
                let failRunID = failCoord.activeRunID
                let failConfirmTask = Task { @MainActor in
                    await failCoord.confirmExternalCameraUse(extIdentity)
                }
                await Task.yield()
                failCoord.approveExternalCameraUse()
                _ = await failConfirmTask.value
                failCoord.handleEngineEvent(.cameraSelected(extIdentity), runID: failRunID)
                let freshBatch = EnrollmentSampleBatch(
                    enrollmentID: freshUserID,
                    createdAt: Date(),
                    usedFewerAngles: false,
                    configurationDisplayAngle: 15.0,
                    effectivePitchOffsetDegrees: -6.5,
                    samplesByDirection: [:]
                )
                failCoord.handleEngineEvent(.enrollmentCompleted(freshBatch), runID: failRunID)
                for _ in 0..<60 {
                    if failCoord.step == .failed(.sessionInterrupted) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let usersAfterFreshRollback = await coordAdj.enrolledUserIDs()
                let freshRollbackOK = (failCoord.step == .failed(.sessionInterrupted)
                    && usersAfterFreshRollback.isEmpty
                    && ((try? failStore.load()) == nil))
                failCoord.shutdown()

                // Replacement enrollment rollback preserves the prior enrolled template bit-for-bit!
                let existingID = UUID()
                let vecOrig = (0..<512).map { $0 == 2 ? Float(1.0) : Float(0.0) }
                let vecReplacement = (0..<512).map { $0 == 3 ? Float(1.0) : Float(0.0) }
                _ = try! await coordAdj.registerEnrolledTemplate(
                    userID: existingID,
                    samples: [EnrollmentFeatureSample(direction: .center, embedding: vecOrig, rawQualityScore: 0.9, captureQuality: 0.9, detectionConfidence: 0.98)],
                    providerID: "test",
                    usedFewerAngles: false
                )
                await coordAdj.commitEnrolledTemplate(userID: existingID)
                let origDigest = await coordAdj.staticTemplateBitwiseDigestHex(userID: existingID)

                let replaceCoord = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: coordRuntime,
                    externalCameraApprovalStore: failStore,
                    sampleConsumer: stubConsumer,
                    initialTarget: .replace(userID: existingID, role: .primary)
                )
                _ = try! await coordAdj.registerEnrolledTemplate(
                    userID: existingID,
                    samples: [EnrollmentFeatureSample(direction: .center, embedding: vecReplacement, rawQualityScore: 0.9, captureQuality: 0.9, detectionConfidence: 0.98)],
                    providerID: "test",
                    usedFewerAngles: false
                )
                let repRunID = replaceCoord.activeRunID
                let repConfirmTask = Task { @MainActor in
                    await replaceCoord.confirmExternalCameraUse(extIdentity)
                }
                await Task.yield()
                replaceCoord.approveExternalCameraUse()
                _ = await repConfirmTask.value
                replaceCoord.handleEngineEvent(.cameraSelected(extIdentity), runID: repRunID)
                let repBatch = EnrollmentSampleBatch(
                    enrollmentID: UUID(),
                    createdAt: Date(),
                    usedFewerAngles: false,
                    configurationDisplayAngle: 15.0,
                    effectivePitchOffsetDegrees: -6.5,
                    samplesByDirection: [:]
                )
                replaceCoord.handleEngineEvent(.enrollmentCompleted(repBatch), runID: repRunID)
                for _ in 0..<60 {
                    if replaceCoord.step == .failed(.sessionInterrupted) { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let digestAfterReplaceRollback = await coordAdj.staticTemplateBitwiseDigestHex(userID: existingID)
                let replaceRollbackOK = (replaceCoord.step == .failed(.sessionInterrupted)
                    && origDigest != nil
                    && digestAfterReplaceRollback == origDigest)
                replaceCoord.shutdown()

                check(
                    "T25 CaptureCoordinator Fewer-Angles Approval Persistence, Disconnect (.noCameraDetected, <100ms), Cancellation & Keychain Failure Template Rollback",
                    fewerAnglesOK && disconnectOK && preDisconnectOK && cancelTaskOK && freshRollbackOK && replaceRollbackOK,
                    "fewerAngles=\(fewerAnglesOK) (survivedTimeout=\(consentSurvivedTimeout),refresh=\(refreshCallbacks)) disconnect=\(disconnectOK) (ms=\(String(format: "%.1f", disconnectElapsedMs))) preDisc=\(preDisconnectOK) cancelTask=\(cancelTaskOK) freshRollback=\(freshRollbackOK) replaceRollback=\(replaceRollbackOK)"
                )
            }

            // ---------------------------------------------------------------------
            // T26: Non-Immediate "Require Password After Display Off" Lid Close +
            //      Immediate Lid Open MUST NOT Activate Lock-Screen State or Trigger
            //      False Manual-Unlock Lockout Reset
            // ---------------------------------------------------------------------
            do {
                nonisolated final class WakeGraceStateBox: @unchecked Sendable {
                    private let lock = NSLock()
                    private var _state: CGSessionLockState = .unlocked
                    private var _uiConfirmed = false
                    private var _nowEpoch: TimeInterval = 1_750_000_000.80

                    var state: CGSessionLockState {
                        get { lock.withLock { _state } }
                        set { lock.withLock { _state = newValue } }
                    }
                    var uiConfirmed: Bool {
                        get { lock.withLock { _uiConfirmed } }
                        set { lock.withLock { _uiConfirmed = newValue } }
                    }
                    var nowEpoch: TimeInterval {
                        get { lock.withLock { _nowEpoch } }
                        set { lock.withLock { _nowEpoch = newValue } }
                    }
                }

                let graceTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-wake-grace-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: graceTmp) }
                let graceLogURL = graceTmp.appendingPathComponent("wake-grace-events.jsonl")

                let graceBox = WakeGraceStateBox()
                let graceMonitor = LockScreenSessionMonitor(
                    lockDebounce: 0.01,
                    unlockDebounce: 0.01,
                    deferInitialQuery: true,
                    sessionLockStateProvider: { graceBox.state },
                    lockUIShowingProvider: { graceBox.uiConfirmed },
                    confirmedLockUIShowingProvider: { graceBox.uiConfirmed },
                    screenSaverRunningProvider: { false },
                    wallClockEpochProvider: { graceBox.nowEpoch }
                )

                // Seed adjudicator into `.lockedOut(.reauthTimeout)` (timeout=2700s with no manual auth yet)
                // so any spurious `handleScreenUnlocked()` call would falsely clear lockout!
                let graceAdj = UnlockAdjudicator(
                    templateVault: tVault,
                    escrowVault: eVault,
                    calibrator: cal,
                    lockoutStore: InMemoryLockoutStore(),
                    nowProvider: { clock.now() },
                    monotonicNowProvider: { clock.monotonicNow() },
                    loginSessionTokenProvider: { "boot:BOOT-GRACE|audit:950" }
                )
                let graceAgent = LockScreenUnlockAgent(
                    configuration: LockScreenUnlockAgentConfiguration(
                        attachToCGSSpace: false,
                        startIslandController: false,
                        publishSystemStatusSnapshots: false,
                        muteAudio: true,
                        maxFailedAttempts: 5,
                        attemptTimeoutSeconds: 120.0,
                        reauthTimeoutSeconds: 2700.0,
                        eventLogURL: graceLogURL
                    ),
                    initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 2700.0),
                    preserveConfigurationLimits: true,
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: graceAdj),
                    externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                    sessionMonitor: graceMonitor,
                    legacyKeychainMigrationHandler: { .alreadyCompleted }
                )
                var onUnlockedCallbackCount = 0
                graceAgent.onScreenUnlocked = {
                    onUnlockedCallbackCount += 1
                }

                graceAgent.start()
                await graceAgent.waitForStartupReady()
                let lockedOutBeforeLidClose = (await graceAdj.syncState() == .lockedOut(reason: .reauthTimeout))

                // 1. User closes MacBook lid with "Require password after 5 minutes":
                //    display sleeps, loginwindow sets CGSSessionScreenIsLocked=true & CGSSessionScreenLockedTime=now+300.
                let wsnc = NSWorkspace.shared.notificationCenter
                let dnc = DistributedNotificationCenter.default()
                wsnc.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                graceBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: 1_750_000_300.0)
                graceBox.uiConfirmed = false
                dnc.postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
                try? await Task.sleep(for: .milliseconds(50))

                let unlockedWhileClosedInGrace = (!graceAgent.isScreenLocked && graceAgent.phase == .standbyUnlocked)

                // 2. User immediately opens MacBook lid 1.5 s later while CGSSessionScreenIsLocked is still true!
                graceBox.nowEpoch = 1_750_000_002.30
                wsnc.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
                try? await Task.sleep(for: .milliseconds(50))

                let unlockedAfterImmediateOpen = (!graceAgent.isScreenLocked && graceAgent.phase == .standbyUnlocked)

                // 3. loginwindow finishes `No_Lock_UI_Shown` and clears CGSSessionScreenIsLocked + posts screenIsUnlocked.
                graceBox.state = .unlocked
                dnc.postNotificationName(Notification.Name("com.apple.screenIsUnlocked"), object: nil, userInfo: nil, deliverImmediately: true)
                try? await Task.sleep(for: .milliseconds(60))

                let lockoutPreservedAfterGraceOpen = (await graceAdj.syncState() == .lockedOut(reason: .reauthTimeout))
                let zeroFalseUnlockCallbacks = (onUnlockedCallbackCount == 0)

                // 4. Now close lid again, wait PAST the 5-minute grace period, and open lid -> MUST activate!
                graceBox.nowEpoch = 1_750_001_000.80
                wsnc.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                graceBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: 1_750_001_300.0)
                graceBox.uiConfirmed = false
                graceMonitor.recalibrateNow()
                let stillUnlockedBeforeExpiry = !graceAgent.isScreenLocked

                graceBox.nowEpoch = 1_750_001_310.00 // 10 s past 5-minute grace deadline
                graceBox.uiConfirmed = true
                wsnc.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
                try? await Task.sleep(for: .milliseconds(80))

                let lockedAfterGraceExpiredWake = graceAgent.isScreenLocked

                // 5. Post-unlock Lock UI teardown shield hold (`isSessionLocked == false`, `isLockUIShown == true`):
                //    a wake arriving while Lock UI is still fading out MUST NOT restart a lock cycle!
                wsnc.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
                graceBox.state = .unlocked
                graceBox.uiConfirmed = true // Lock UI still briefly tearing down after unlock
                wsnc.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
                try? await Task.sleep(for: .milliseconds(60))
                let shieldHoldSnapshotOK = (!graceMonitor.snapshot.isSessionLocked && graceMonitor.snapshot.isLockUIShown)

                graceAgent.stop()

                // Inspect flushed audit log: zero false lock/manual-unlock events during step 1-3,
                // exactly ONE `wakePassthrough` lock cycle during step 4, and ZERO extra cycle during step 5.
                var graceLogText = ""
                for _ in 0..<40 {
                    if let content = try? String(contentsOf: graceLogURL, encoding: .utf8),
                       content.contains("lock_cycle_begin") {
                        graceLogText = content
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let lockCycleBeginCount = graceLogText.components(separatedBy: "\"event\":\"lock_cycle_begin\"").count - 1
                let noDeferredSleepLock = !graceLogText.contains("\"event\":\"lock_detected_while_display_asleep\"")
                let noFalseManualUnlock = !graceLogText.contains("\"event\":\"unlocked_manually\"")
                let expiredWakeUsedPassthrough = graceLogText.contains("gateMode=wakePassthrough")

                check(
                    "T26 Non-Immediate Password Grace Period & Post-Unlock Shield-Hold Wake Guard",
                    lockedOutBeforeLidClose
                        && unlockedWhileClosedInGrace
                        && unlockedAfterImmediateOpen
                        && lockoutPreservedAfterGraceOpen
                        && zeroFalseUnlockCallbacks
                        && stillUnlockedBeforeExpiry
                        && lockedAfterGraceExpiredWake
                        && shieldHoldSnapshotOK
                        && lockCycleBeginCount == 1
                        && noDeferredSleepLock
                        && noFalseManualUnlock
                        && expiredWakeUsedPassthrough,
                    "preLockout=\(lockedOutBeforeLidClose) closedGrace=\(unlockedWhileClosedInGrace) openGrace=\(unlockedAfterImmediateOpen) preserved=\(lockoutPreservedAfterGraceOpen) unlockCb=\(onUnlockedCallbackCount) preExp=\(stillUnlockedBeforeExpiry) postExp=\(lockedAfterGraceExpiredWake) shieldHold=\(shieldHoldSnapshotOK) cycles=\(lockCycleBeginCount) noSleepDef=\(noDeferredSleepLock) noFalseManual=\(noFalseManualUnlock) passthrough=\(expiredWakeUsedPassthrough)"
                )
            }

            // ---------------------------------------------------------------------
            // T27: UnlockDistancePreset Settings Compatibility & FaceProximityGeometry Invariance
            // ---------------------------------------------------------------------
            do {
                let defaultSettings = RecognizeMeSettings()
                let legacyJSON = #"{"schemaVersion":1,"agentEnabled":true,"delayUnlockAfterLock":false,"maxFailedAttempts":5}"#
                let legacyDecoded = try? JSONDecoder().decode(RecognizeMeSettings.self, from: Data(legacyJSON.utf8))
                let corruptJSON = #"{"schemaVersion":1,"agentEnabled":true,"unlockDistance":"ultra_far_unknown"}"#
                let corruptDecoded = try? JSONDecoder().decode(RecognizeMeSettings.self, from: Data(corruptJSON.utf8))

                var closeSettings = RecognizeMeSettings(unlockDistance: .close)
                closeSettings.sanitize()
                let closeRT = (try? JSONEncoder().encode(closeSettings))
                    .flatMap { try? JSONDecoder().decode(RecognizeMeSettings.self, from: $0) }
                let anyRT = (try? JSONEncoder().encode(RecognizeMeSettings(unlockDistance: .any)))
                    .flatMap { try? JSONDecoder().decode(RecognizeMeSettings.self, from: $0) }

                // Square face taking 25% of short side on 720p (16:9), 1080p (16:9), 480p (4:3), and portrait (720x1280):
                let box720 = CGRect(x: 0.4, y: 0.4, width: 180.0 / 1280.0, height: 180.0 / 720.0)
                let box1080 = CGRect(x: 0.4, y: 0.4, width: 270.0 / 1920.0, height: 270.0 / 1080.0)
                let box480 = CGRect(x: 0.4, y: 0.4, width: 120.0 / 640.0, height: 120.0 / 480.0)
                let boxPortrait = CGRect(x: 0.4, y: 0.4, width: 180.0 / 720.0, height: 180.0 / 1280.0)

                let span720 = FaceProximityGeometry.faceSpanRatio(visionBoundingBox: box720, imageWidth: 1280, imageHeight: 720)
                let span1080 = FaceProximityGeometry.faceSpanRatio(visionBoundingBox: box1080, imageWidth: 1920, imageHeight: 1080)
                let span480 = FaceProximityGeometry.faceSpanRatio(visionBoundingBox: box480, imageWidth: 640, imageHeight: 480)
                let spanPortrait = FaceProximityGeometry.faceSpanRatio(visionBoundingBox: boxPortrait, imageWidth: 720, imageHeight: 1280)

                // Algebraic parity with enrollment `FaceCapturePipelineWorker` visible-square span formula.
                let sensorAspect = 1280.0 / 720.0
                let enrollSpan720 = max(Double(box720.width) * sensorAspect, Double(box720.height))

                let spansInvariant = abs(span720 - 0.25) < 1e-6
                    && abs(span1080 - 0.25) < 1e-6
                    && abs(span480 - 0.25) < 1e-6
                    && abs(spanPortrait - 0.25) < 1e-6
                    && abs(span720 - enrollSpan720) < 1e-9

                let thresholdOrderOK = UnlockDistancePreset.close.minFaceSpanRatio > UnlockDistancePreset.normal.minFaceSpanRatio
                    && UnlockDistancePreset.normal.minFaceSpanRatio > UnlockDistancePreset.any.minFaceSpanRatio
                    && UnlockDistancePreset.any.minFaceSpanRatio == 0.0
                    && UnlockDistancePreset.normal.absenceExitFaceSpanRatio < UnlockDistancePreset.normal.minFaceSpanRatio

                check(
                    "T27 UnlockDistancePreset Settings Compatibility & FaceProximityGeometry Invariance",
                    defaultSettings.unlockDistance == .normal
                        && legacyDecoded?.unlockDistance == .normal
                        && corruptDecoded?.unlockDistance == .normal
                        && closeRT?.unlockDistance == .close
                        && anyRT?.unlockDistance == .any
                        && spansInvariant
                        && thresholdOrderOK,
                    "default=\(defaultSettings.unlockDistance) legacy=\(String(describing: legacyDecoded?.unlockDistance)) corrupt=\(String(describing: corruptDecoded?.unlockDistance)) closeRT=\(String(describing: closeRT?.unlockDistance)) anyRT=\(String(describing: anyRT?.unlockDistance)) spans=(\(span720),\(span1080),\(span480),\(spanPortrait)) enroll=\(enrollSpan720)"
                )
            }

            // ---------------------------------------------------------------------
            // T28: FaceProximityHysteresis + LockScreenUnlockGate Boundary & Passerby Immunity
            // ---------------------------------------------------------------------
            do {
                var hyst = FaceProximityHysteresis(preset: .normal) // enter=0.22, exit=0.187
                var gate = LockScreenUnlockGate(absenceThresholdSeconds: 1.5)
                _ = gate.beginCycle(lockTime: 100.0, entryMode: .strictObservation)

                // 1. User seated at Mac (span=0.30 >= 0.22) -> present.
                let seatedPresent = hyst.evaluate(maxFaceSpanRatio: 0.30)
                _ = gate.ingestObservationFrame(facePresent: seatedPresent, timestamp: 100.2)

                // 2. User leans back slightly into hysteresis band (0.20, between 0.187 and 0.22) for 2.0 s:
                //    MUST stay latched as present so minor posture wobble never triggers absence -> arrival!
                var stayedPresentDuringWobble = true
                for step in 1...20 {
                    let p = hyst.evaluate(maxFaceSpanRatio: 0.20)
                    stayedPresentDuringWobble = stayedPresentDuringWobble && p
                    let t = gate.ingestObservationFrame(facePresent: p, timestamp: 100.2 + Double(step) * 0.1)
                    if case .opened = t { stayedPresentDuringWobble = false }
                }
                let stillObservingAfterWobble = gate.isObserving && !gate.isAbsenceSatisfied

                // 3. User steps back ~1 m (span=0.16 < 0.187) -> drops out of presence and completes 1.5 s absence!
                var absenceSatisfied = false
                for step in 0...18 {
                    let p = hyst.evaluate(maxFaceSpanRatio: 0.16)
                    let t = gate.ingestObservationFrame(facePresent: p, timestamp: 103.0 + Double(step) * 0.1)
                    if case .absenceWindowSatisfied = t {
                        absenceSatisfied = true
                    }
                }

                // 4. Passerby walks past at ~1 m (span=0.19 < 0.22 enter threshold) -> MUST NOT open gate!
                let passerbyPresent = hyst.evaluate(maxFaceSpanRatio: 0.19)
                let passerbyTransition = gate.ingestObservationFrame(facePresent: passerbyPresent, timestamp: 106.0)
                let passerbyBlocked = !passerbyPresent && !gate.isAllowed && passerbyTransition == .unchanged

                // 5. Owner sits back down (span=0.29 >= 0.22) -> opens gate cleanly via Trigger A!
                let ownerPresent = hyst.evaluate(maxFaceSpanRatio: 0.29)
                let ownerTransition = gate.ingestObservationFrame(facePresent: ownerPresent, timestamp: 107.0)
                var openedOnOwnerReturn = false
                if case .opened(.arrivalAfterAbsence) = ownerTransition {
                    openedOnOwnerReturn = true
                }

                check(
                    "T28 FaceProximityHysteresis + LockScreenUnlockGate Boundary Wobble & Passerby Immunity",
                    seatedPresent
                        && stayedPresentDuringWobble
                        && stillObservingAfterWobble
                        && absenceSatisfied
                        && passerbyBlocked
                        && ownerPresent
                        && openedOnOwnerReturn,
                    "seated=\(seatedPresent) wobbleOK=\(stayedPresentDuringWobble) stillObs=\(stillObservingAfterWobble) absOK=\(absenceSatisfied) passerbyBlocked=\(passerbyBlocked) ownerOpened=\(openedOnOwnerReturn)"
                )
            }

            // ---------------------------------------------------------------------
            // T29 & T30: AuthenticationSession Proximity Gate, Live Update, Stale Quorum & Settle
            // ---------------------------------------------------------------------
            do {
                nonisolated final class ScriptedFacePrintProvider: FacePrintModelProvider, @unchecked Sendable {
                    let kind: FacePrintProviderKind = .coreMLArcFace
                    let providerIdentifier: String = "scripted-proximity-test"
                    let inputSideLength: Int = 112
                    let isAvailable: Bool = true
                    private let lock = NSLock()
                    private var queue: [[Float]]
                    private let fallback: [Float]
                    private var count: Int = 0

                    init(queue: [[Float]] = [], fallback: [Float]) {
                        self.queue = queue
                        self.fallback = fallback
                    }

                    var callCount: Int { lock.withLock { count } }

                    func extractFacePrint(from crop: GrayscaleFaceCrop) throws -> FacePrintOutput {
                        let (idx, base): (Int, [Float]) = lock.withLock {
                            count += 1
                            let vec = queue.isEmpty ? fallback : queue.removeFirst()
                            return (count, vec)
                        }
                        // Inject tiny natural inter-frame micro-variation so static-replay detector sees live variance.
                        var varied = base
                        varied[2] = Float(idx) * 0.02
                        let (normed, _) = FacePrintVectorMath.l2Normalize(varied)
                        return FacePrintOutput(
                            embedding: normed,
                            confidence: 0.92,
                            inferenceMilliseconds: 1.0,
                            providerID: providerIdentifier
                        )
                    }
                }

                nonisolated final class CountingLiveAntiSpoofProvider: AntiSpoofingModelProvider, @unchecked Sendable {
                    let modelIdentifier: String = "mock-live-pad"
                    let modelVersion: String = "1.0.0"
                    let deploymentThreshold: Float = 0.53
                    let inputSideLength: Int = 384
                    let isAvailable: Bool = true
                    private let lock = NSLock()
                    private var count: Int = 0
                    var callCount: Int { lock.withLock { count } }

                    func evaluateLiveness(
                        grayscaleCrop384: GrayscaleFaceCrop,
                        landmarks: FivePointFaceLandmarks?
                    ) throws -> AntiSpoofModelOutput {
                        lock.withLock { count += 1 }
                        var emb = [Float](repeating: 0, count: 256)
                        emb[0] = 1.0
                        return AntiSpoofModelOutput(livenessScore: 0.95, logCosine: 0.95, embedding256: emb)
                    }
                }

                nonisolated final class ProgressRecorder: @unchecked Sendable {
                    private let lock = NSLock()
                    private var firstFaceCount = 0
                    private var tooFarCount = 0
                    private var quorumResetCount = 0
                    private var failureCount = 0
                    private var successCount = 0

                    func record(_ result: IdentityMatchingResult) {
                        lock.withLock {
                            switch result {
                            case .progress(.firstFaceDetected):
                                firstFaceCount += 1
                            case .progress(.faceTooFar):
                                tooFarCount += 1
                            case .progress(.quorumReset):
                                quorumResetCount += 1
                            case .failure:
                                failureCount += 1
                            case .success:
                                successCount += 1
                            case .precheckFailure:
                                break
                            }
                        }
                    }

                    func snapshot() -> (firstFace: Int, tooFar: Int, quorumResets: Int, failures: Int, successes: Int) {
                        lock.withLock { (firstFaceCount, tooFarCount, quorumResetCount, failureCount, successCount) }
                    }
                }

                func make720pImage() -> CGImage {
                    let cs = CGColorSpaceCreateDeviceRGB()
                    let ctx = CGContext(
                        data: nil,
                        width: 1280,
                        height: 720,
                        bitsPerComponent: 8,
                        bytesPerRow: 1280 * 4,
                        space: cs,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                    )!
                    ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0))
                    ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
                    return ctx.makeImage()!
                }

                func makeObs(spanRatio: Double) -> VNFaceObservation {
                    let sidePx = spanRatio * 720.0
                    let normW = sidePx / 1280.0
                    let normH = sidePx / 720.0
                    let rect = CGRect(
                        x: (1.0 - normW) * 0.5,
                        y: (1.0 - normH) * 0.5,
                        width: normW,
                        height: normH
                    )
                    return VNFaceObservation(boundingBox: rect)
                }

                let frame720 = make720pImage()
                let farObs = makeObs(spanRatio: 0.16)       // 115x115 px (< 0.22 normal, >= 60 px PAD floor)
                let midObs = makeObs(spanRatio: 0.24)       // 173x173 px (>= 0.22 normal, < 0.28 close)
                let closeObs = makeObs(spanRatio: 0.32)     // 230x230 px (>= 0.28 close)
                let tinySub60Obs = makeObs(spanRatio: 0.06) // 43x43 px (< 60 px hard PAD floor)

                let proxVaultDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-prox-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: proxVaultDir) }
                let proxVault = TemplateVault(
                    vaultDirectoryURL: proxVaultDir,
                    keychainService: "ryo.RecognizeMe.test.prox",
                    keyStore: InMemoryTestKeyStore()
                )
                let proxEscrow = EscrowSecretVault(
                    service: "ryo.RecognizeMe.test.prox.\(UUID().uuidString)",
                    account: "escrow",
                    keychainBackend: InMemoryKeychainBackend()
                )
                try? proxEscrow.storeSecret(Data("prox-secret".utf8), label: "Prox")
                let proxAuditURL = proxVaultDir.appendingPathComponent("pad-audit.jsonl")

                let proxAdj = UnlockAdjudicator(
                    templateVault: proxVault,
                    escrowVault: proxEscrow,
                    calibrator: cal,
                    maxConsecutiveFailures: 5,
                    persistLockoutState: false,
                    reauthPolicy: .disabled
                )
                var baseVec = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
                baseVec[0] = 1.0
                let proxUser = UUID()
                _ = try? await proxAdj.registerEnrolledTemplate(
                    userID: proxUser,
                    samples: [
                        EnrollmentFeatureSample(
                            direction: .center,
                            embedding: baseVec,
                            rawQualityScore: 0.92,
                            captureQuality: 0.9,
                            detectionConfidence: 0.98
                        )
                    ],
                    providerID: "scripted-proximity-test",
                    usedFewerAngles: true,
                    faceRole: .primary
                )

                // T29: 10 far frames ignored with zero inference and zero failed attempts; live switch to `.any` unlocks
                // while still rejecting sub-60px; `.close` rejects `0.24` and unlocks `0.32`.
                let fp29 = ScriptedFacePrintProvider(fallback: baseVec)
                let pad29 = CountingLiveAntiSpoofProvider()
                let rec29 = ProgressRecorder()
                let session29 = AuthenticationSession(
                    provider: fp29,
                    adjudicator: proxAdj,
                    antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: pad29, auditLogURL: proxAuditURL),
                    minFaceSpanRatio: UnlockDistancePreset.normal.minFaceSpanRatio,
                    minDetectionConfidence: FaceProximityGeometry.defaultMinDetectionConfidence
                )
                let s29Started = await session29.start { rec29.record($0) }
                var anyFarVerdict = false
                for i in 0..<10 {
                    let res = await session29.submitFrame(
                        frame720,
                        timestamp: 10.0 + Double(i) * 0.1,
                        precomputedObservation: farObs,
                        precomputedCaptureQuality: 0.85
                    )
                    if res != nil { anyFarVerdict = true }
                }
                let snapAfterFar = rec29.snapshot()
                let fpAfterFar = fp29.callCount
                let padAfterFar = pad29.callCount
                let countersAfterFar = await proxAdj.counters()
                let readinessAfterFar = await proxAdj.syncState()

                // Live-update to `.any`: sub-60px is still rejected cleanly, while 115px (`farObs`) now unlocks!
                session29.updateMinFaceSpanRatio(UnlockDistancePreset.any.minFaceSpanRatio)
                let tinyRes = await session29.submitFrame(
                    frame720,
                    timestamp: 12.0,
                    precomputedObservation: tinySub60Obs,
                    precomputedCaptureQuality: 0.85
                )
                let fpAfterTiny = fp29.callCount

                var unlockedAfterAnySwitch = false
                for i in 0..<3 {
                    if let res = await session29.submitFrame(
                        frame720,
                        timestamp: 12.1 + Double(i) * 0.1,
                        precomputedObservation: farObs,
                        precomputedCaptureQuality: 0.85
                    ), case .unlocked(let uid, _, _, true, _) = res, uid == proxUser {
                        unlockedAfterAnySwitch = true
                    }
                }

                // Close preset (0.28): rejects 0.24 (`midObs`) and unlocks 0.32 (`closeObs`).
                let fpClose = ScriptedFacePrintProvider(fallback: baseVec)
                let padClose = CountingLiveAntiSpoofProvider()
                let sessionClose = AuthenticationSession(
                    provider: fpClose,
                    adjudicator: proxAdj,
                    antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: padClose, auditLogURL: proxAuditURL),
                    minFaceSpanRatio: UnlockDistancePreset.close.minFaceSpanRatio,
                    minDetectionConfidence: FaceProximityGeometry.defaultMinDetectionConfidence
                )
                _ = await sessionClose.start { _ in }
                let midIgnored = (await sessionClose.submitFrame(
                    frame720,
                    timestamp: 20.0,
                    precomputedObservation: midObs,
                    precomputedCaptureQuality: 0.85
                ) == nil) && fpClose.callCount == 0
                var closeUnlocked = false
                for i in 0..<3 {
                    if let res = await sessionClose.submitFrame(
                        frame720,
                        timestamp: 20.1 + Double(i) * 0.1,
                        precomputedObservation: closeObs,
                        precomputedCaptureQuality: 0.85
                    ), case .unlocked(let uid, _, _, true, _) = res, uid == proxUser {
                        closeUnlocked = true
                    }
                }

                check(
                    "T29 AuthenticationSession Proximity Gate (Zero Burned Attempts, Zero Inference, Live Update & Close Preset)",
                    s29Started
                        && !anyFarVerdict
                        && snapAfterFar.tooFar == 10
                        && snapAfterFar.firstFace == 0
                        && snapAfterFar.failures == 0
                        && fpAfterFar == 0
                        && padAfterFar == 0
                        && countersAfterFar.totalNoMatch == 0
                        && readinessAfterFar == .ready(enrolledUserCount: 1)
                        && tinyRes == nil
                        && fpAfterTiny == 0
                        && unlockedAfterAnySwitch
                        && midIgnored
                        && closeUnlocked,
                    "farTooFar=\(snapAfterFar.tooFar) firstFace=\(snapAfterFar.firstFace) fpFar=\(fpAfterFar) padFar=\(padAfterFar) noMatch=\(countersAfterFar.totalNoMatch) tinySkipped=\(tinyRes == nil && fpAfterTiny == 0) anyUnlock=\(unlockedAfterAnySwitch) midIgnored=\(midIgnored) closeUnlock=\(closeUnlocked)"
                )

                // Vary every supported distance preset and the span across its excluded interval.
                for preset in UnlockDistancePreset.allCases {
                    let fp = ScriptedFacePrintProvider(fallback: baseVec)
                    let pad = CountingLiveAntiSpoofProvider()
                    let session = AuthenticationSession(provider: fp, adjudicator: proxAdj,
                        antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: pad, auditLogURL: proxAuditURL),
                        minFaceSpanRatio: preset.minFaceSpanRatio)
                    let before = await proxAdj.counters()
                    var ignored = await session.start { _ in }
                    for i in 1...24 {
                        let span = max(60.0 / 720, preset.minFaceSpanRatio) * Double(i) / 25
                        let reply = await session.submitFrame(frame720, timestamp: 100 + Double(i) / 8,
                                                              precomputedObservation: makeObs(spanRatio: span),
                                                              precomputedCaptureQuality: 0.85)
                        ignored = ignored && reply == nil
                    }
                    await session.cancel()
                    let after = await proxAdj.counters()
                    check("Far-face sequences preserve the failure budget for \(preset.rawValue)",
                          ignored && fp.callCount == 0 && pad.callCount == 0 && after.totalNoMatch == before.totalNoMatch)
                }

                // T30a: Stale partial quorum recycling (> 1.5 s gap drops stale imposter frame cleanly).
                var imposterVec = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
                imposterVec[1] = 1.0
                let fpStale = ScriptedFacePrintProvider(queue: [imposterVec], fallback: baseVec)
                let padStale = CountingLiveAntiSpoofProvider()
                let recStale = ProgressRecorder()
                let sessionStale = AuthenticationSession(
                    provider: fpStale,
                    adjudicator: proxAdj,
                    antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: padStale, auditLogURL: proxAuditURL),
                    minFaceSpanRatio: UnlockDistancePreset.normal.minFaceSpanRatio,
                    maxQuorumInterFrameGapSeconds: 1.5,
                    enableApproachSettleFrame: false
                )
                _ = await sessionStale.start { recStale.record($0) }
                let staleFrame1 = await sessionStale.submitFrame(
                    frame720,
                    timestamp: 30.0,
                    precomputedObservation: closeObs,
                    precomputedCaptureQuality: 0.85
                )
                // 2.0 s later (> 1.5 s gap): stale imposter frame MUST be recycled so 3 genuine frames unlock cleanly!
                var staleUnlocked = false
                for i in 0..<3 {
                    if let res = await sessionStale.submitFrame(
                        frame720,
                        timestamp: 32.0 + Double(i) * 0.1,
                        precomputedObservation: closeObs,
                        precomputedCaptureQuality: 0.85
                    ), case .unlocked(let uid, _, _, true, _) = res, uid == proxUser {
                        staleUnlocked = true
                    }
                }
                let staleSnap = recStale.snapshot()
                let countersAfterStale = await proxAdj.counters()

                // T30b: Non-monotonic backward timestamp jump ALSO recycles stale partial quorum safely.
                let fpRegress = ScriptedFacePrintProvider(queue: [imposterVec], fallback: baseVec)
                let recRegress = ProgressRecorder()
                let sessionRegress = AuthenticationSession(
                    provider: fpRegress,
                    adjudicator: proxAdj,
                    antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: CountingLiveAntiSpoofProvider(), auditLogURL: proxAuditURL),
                    minFaceSpanRatio: UnlockDistancePreset.normal.minFaceSpanRatio,
                    maxQuorumInterFrameGapSeconds: 1.5,
                    enableApproachSettleFrame: false
                )
                _ = await sessionRegress.start { recRegress.record($0) }
                _ = await sessionRegress.submitFrame(
                    frame720,
                    timestamp: 35.0,
                    precomputedObservation: closeObs,
                    precomputedCaptureQuality: 0.85
                )
                var regressUnlocked = false
                for i in 0..<3 {
                    if let res = await sessionRegress.submitFrame(
                        frame720,
                        timestamp: 34.0 + Double(i) * 0.1, // backward jump from 35.0 -> 34.0 triggers recycle
                        precomputedObservation: closeObs,
                        precomputedCaptureQuality: 0.85
                    ), case .unlocked(let uid, _, _, true, _) = res, uid == proxUser {
                        regressUnlocked = true
                    }
                }
                let regressSnap = recRegress.snapshot()

                // T30b: Rising-edge approach settle frame:
                //   - Seated user (no prior far/absence): unlocks in 3 frames (0 skipped).
                //   - Walking from `.faceTooFar` into range: skips exactly 1 boundary frame (imposter), then 3 genuine unlock!
                let fpSeated = ScriptedFacePrintProvider(fallback: baseVec)
                let sessionSeated = AuthenticationSession(
                    provider: fpSeated,
                    adjudicator: proxAdj,
                    antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: CountingLiveAntiSpoofProvider(), auditLogURL: proxAuditURL),
                    minFaceSpanRatio: UnlockDistancePreset.normal.minFaceSpanRatio,
                    enableApproachSettleFrame: true
                )
                _ = await sessionSeated.start { _ in }
                var seatedUnlockedIn3 = false
                for i in 0..<3 {
                    if let res = await sessionSeated.submitFrame(
                        frame720,
                        timestamp: 40.0 + Double(i) * 0.1,
                        precomputedObservation: closeObs,
                        precomputedCaptureQuality: 0.85
                    ), case .unlocked = res {
                        seatedUnlockedIn3 = true
                    }
                }

                let fpWalk = ScriptedFacePrintProvider(fallback: baseVec)
                let sessionWalk = AuthenticationSession(
                    provider: fpWalk,
                    adjudicator: proxAdj,
                    antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: CountingLiveAntiSpoofProvider(), auditLogURL: proxAuditURL),
                    minFaceSpanRatio: UnlockDistancePreset.normal.minFaceSpanRatio,
                    enableApproachSettleFrame: true
                )
                _ = await sessionWalk.start { _ in }
                // 1. Far frame sets rising-edge settle flag.
                _ = await sessionWalk.submitFrame(
                    frame720,
                    timestamp: 50.0,
                    precomputedObservation: farObs,
                    precomputedCaptureQuality: 0.85
                )
                // 2. First close frame is skipped for motion settle (zero FacePrint calls).
                let settleFrameRes = await sessionWalk.submitFrame(
                    frame720,
                    timestamp: 50.1,
                    precomputedObservation: closeObs,
                    precomputedCaptureQuality: 0.85
                )
                let fpAfterSettleSkip = fpWalk.callCount
                // 3. Next 3 settled close frames unlock cleanly!
                var walkUnlockedAfterSettle = false
                for i in 0..<3 {
                    if let res = await sessionWalk.submitFrame(
                        frame720,
                        timestamp: 50.2 + Double(i) * 0.1,
                        precomputedObservation: closeObs,
                        precomputedCaptureQuality: 0.85
                    ), case .unlocked(let uid, _, _, true, _) = res, uid == proxUser {
                        walkUnlockedAfterSettle = true
                    }
                }
                let countersAfterWalk = await proxAdj.counters()

                check(
                    "T30 Stale Partial-Quorum Recycling, Backward Clock Guard & Rising-Edge Approach Settle Frame",
                    staleFrame1 == nil
                        && staleUnlocked
                        && staleSnap.quorumResets == 1
                        && staleSnap.failures == 0
                        && countersAfterStale.totalNoMatch == 0
                        && regressUnlocked
                        && regressSnap.quorumResets == 1
                        && regressSnap.failures == 0
                        && seatedUnlockedIn3
                        && fpSeated.callCount == 3
                        && settleFrameRes == nil
                        && fpAfterSettleSkip == 0
                        && walkUnlockedAfterSettle
                        && fpWalk.callCount == 3
                        && countersAfterWalk.totalNoMatch == 0,
                    "staleUnlock=\(staleUnlocked)(resets=\(staleSnap.quorumResets),fail=\(staleSnap.failures)) regressUnlock=\(regressUnlocked)(resets=\(regressSnap.quorumResets)) seated3=\(seatedUnlockedIn3)(calls=\(fpSeated.callCount)) settleSkip=\(settleFrameRes == nil && fpAfterSettleSkip == 0) walkUnlock=\(walkUnlockedAfterSettle)(calls=\(fpWalk.callCount)) totalNoMatch=\(countersAfterWalk.totalNoMatch)"
                )
            }

            // =========================================================================
            // T31: Enrollment Preview Center Stage Follow (Display-Only, Deadzone,
            //      Smooth Recenter, Zero Overshoot, Zero Black Edges & Reduce Motion)
            // =========================================================================
            do {
                let cardBounds = CGRect(x: 0, y: 0, width: 276, height: 276)

                func coversCard(_ transform: EnrollmentPreviewFollowTransform, flipped: Bool) -> Bool {
                    let affine = transform.layerAffineTransform(in: cardBounds, isGeometryFlipped: flipped)
                    let halfW = cardBounds.width * 0.5
                    let halfH = cardBounds.height * 0.5
                    let minX = cardBounds.midX - affine.a * halfW + affine.tx
                    let maxX = cardBounds.midX + affine.a * halfW + affine.tx
                    let minY = cardBounds.midY - affine.d * halfH + affine.ty
                    let maxY = cardBounds.midY + affine.d * halfH + affine.ty
                    return minX <= cardBounds.minX + 1e-6
                        && maxX >= cardBounds.maxX - 1e-6
                        && minY <= cardBounds.minY + 1e-6
                        && maxY >= cardBounds.maxY - 1e-6
                }

                // T31a: Center deadzone keeps preview motionless on small jitter.
                var ctrl = EnrollmentPreviewFollowController(reduceMotion: false)
                ctrl.reset(at: 0.0)
                var deadzoneRemainedIdentity = true
                for i in 1...40 {
                    let t = Double(i) * 0.08
                    let jx: CGFloat = (i % 2 == 0) ? 0.522 : 0.478
                    let jy: CGFloat = (i % 3 == 0) ? 0.518 : 0.482
                    _ = ctrl.updateFaceCenter(CGPoint(x: jx, y: jy), at: t)
                    let xf = ctrl.advance(to: t + 0.016)
                    if xf != .identity || !ctrl.isSettled {
                        deadzoneRemainedIdentity = false
                    }
                }

                // T31b: Cardinal directions + monotonic approach (zero overshoot) + 5.5% ceiling + no black edges.
                var directionSignsOK = true
                let cardinalTests: [(CGPoint, (EnrollmentPreviewFollowTransform, CGAffineTransform) -> Bool)] = [
                    // Face right -> shift video left (offset.width < 0, tx < 0)
                    (CGPoint(x: 0.78, y: 0.50), { xf, af in xf.offset.width < -0.02 && abs(xf.offset.height) < 1e-6 && af.tx < 0 }),
                    // Face left -> shift video right (offset.width > 0, tx > 0)
                    (CGPoint(x: 0.22, y: 0.50), { xf, af in xf.offset.width > 0.02 && abs(xf.offset.height) < 1e-6 && af.tx > 0 }),
                    // Face top (Vision y=0.78) -> shift video down (offset.height > 0; unflipped AppKit ty < 0)
                    (CGPoint(x: 0.50, y: 0.78), { xf, af in xf.offset.height > 0.02 && abs(xf.offset.width) < 1e-6 && af.ty < 0 }),
                    // Face bottom (Vision y=0.22) -> shift video up (offset.height < 0; unflipped AppKit ty > 0)
                    (CGPoint(x: 0.50, y: 0.22), { xf, af in xf.offset.height < -0.02 && abs(xf.offset.width) < 1e-6 && af.ty > 0 }),
                ]
                for (pt, predicate) in cardinalTests {
                    var dirCtrl = EnrollmentPreviewFollowController(reduceMotion: false)
                    dirCtrl.reset(at: 0.0)
                    _ = dirCtrl.updateFaceCenter(pt, at: 0.0)
                    for step in 1...180 {
                        _ = dirCtrl.advance(to: Double(step) / 120.0)
                    }
                    let xf = dirCtrl.currentTransform
                    let af = xf.layerAffineTransform(in: cardBounds, isGeometryFlipped: false)
                    if !predicate(xf, af) || !coversCard(xf, flipped: false) || !coversCard(xf, flipped: true) {
                        directionSignsOK = false
                    }
                }

                // Step response at 120 Hz: monotonic, zero overshoot, <= 5.5% pan, continuous velocity, full edge coverage.
                var stepCtrl = EnrollmentPreviewFollowController(reduceMotion: false)
                stepCtrl.reset(at: 0.0)
                _ = stepCtrl.updateFaceCenter(CGPoint(x: 1.25, y: 0.95), at: 0.0)
                var prevRadius: CGFloat = 0.0
                var monotonicApproach = true
                var maxStepDelta: CGFloat = 0.0
                var allFramesCoverCard = true
                var maxObservedPan: CGFloat = 0.0
                for step in 1...300 {
                    let t = Double(step) / 120.0
                    let xf = stepCtrl.advance(to: t)
                    let r = hypot(xf.offset.width, xf.offset.height)
                    if r + 1e-7 < prevRadius {
                        monotonicApproach = false
                    }
                    maxStepDelta = max(maxStepDelta, abs(r - prevRadius))
                    prevRadius = r
                    maxObservedPan = max(maxObservedPan, r)
                    if !coversCard(xf, flipped: false) || !coversCard(xf, flipped: true) {
                        allFramesCoverCard = false
                    }
                }
                let panWithinCeiling = maxObservedPan <= stepCtrl.config.maxPanFraction + 1e-6
                    && maxObservedPan >= stepCtrl.config.maxPanFraction * 0.95
                let settledAfterApproach = stepCtrl.isSettled

                // T31c: Off-center floating tracking deadzone absorbs resting jitter with zero movement.
                var holdCtrl = EnrollmentPreviewFollowController(reduceMotion: false)
                holdCtrl.reset(at: 0.0)
                _ = holdCtrl.updateFaceCenter(CGPoint(x: 0.66, y: 0.50), at: 0.0)
                for step in 1...240 {
                    _ = holdCtrl.advance(to: Double(step) / 120.0)
                }
                // Let one small outer jitter settle the leash envelope, then verify subsequent +/-0.008 sway stays locked.
                _ = holdCtrl.updateFaceCenter(CGPoint(x: 0.668, y: 0.50), at: 2.08)
                for step in 1...180 {
                    _ = holdCtrl.advance(to: 2.08 + Double(step) / 120.0)
                }
                let lockedTransform = holdCtrl.currentTransform
                var offCenterJitterLocked = holdCtrl.isSettled
                for i in 1...40 {
                    let t = 4.0 + Double(i) * 0.08
                    let swayX: CGFloat = (i % 2 == 0) ? 0.654 : 0.668
                    let changed = holdCtrl.updateFaceCenter(CGPoint(x: swayX, y: 0.50), at: t)
                    let xf = holdCtrl.advance(to: t + 0.016)
                    if changed || xf != lockedTransform || !holdCtrl.isSettled {
                        offCenterJitterLocked = false
                    }
                }

                // T31d: Brief 1-2 frame drop does not recenter; sustained face loss smoothly recenters without jump cut.
                let preDropTransform = holdCtrl.currentTransform
                _ = holdCtrl.updateFaceCenter(nil, at: 8.0)
                _ = holdCtrl.advance(to: 8.12)
                let heldDuringGrace = holdCtrl.currentTransform == preDropTransform
                // Face returns within grace window -> stays locked without recentering.
                _ = holdCtrl.updateFaceCenter(CGPoint(x: 0.661, y: 0.50), at: 8.16)
                _ = holdCtrl.advance(to: 8.20)
                let recoveredWithoutJump = holdCtrl.currentTransform == preDropTransform

                // Sustained face loss via a SINGLE coalesced `nil` event -> grace hold, then monotonic smooth glide back to .identity.
                _ = holdCtrl.updateFaceCenter(nil, at: 9.0)
                var recenterMonotonic = true
                var recenterMaxStepDelta: CGFloat = 0.0
                var recenterPrevRadius = hypot(holdCtrl.currentTransform.offset.width, holdCtrl.currentTransform.offset.height)
                for step in 1...360 {
                    let t = 9.0 + Double(step) / 120.0
                    let xf = holdCtrl.advance(to: t)
                    let r = hypot(xf.offset.width, xf.offset.height)
                    if r > recenterPrevRadius + 1e-7 {
                        recenterMonotonic = false
                    }
                    recenterMaxStepDelta = max(recenterMaxStepDelta, abs(r - recenterPrevRadius))
                    recenterPrevRadius = r
                    if !coversCard(xf, flipped: false) {
                        allFramesCoverCard = false
                    }
                }
                let recenteredToIdentity = holdCtrl.currentTransform == .identity && holdCtrl.isSettled

                // Off-window wake clock sync + out-of-order bind/unbind ownership safety.
                let wakeDriver = EnrollmentPreviewFollowDriver(reduceMotion: false)
                wakeDriver.reset(at: 10.0)
                wakeDriver.updateFaceCenter(CGPoint(x: 0.85, y: 0.50), at: 10.0)
                wakeDriver.markDisplayLinkStarted(at: 10.25)
                let firstWakeTransform = wakeDriver.advance(to: 10.25 + 1.0 / 120.0)
                let wakeStepSmooth = hypot(firstWakeTransform.offset.width, firstWakeTransform.offset.height) < 0.001

                final class DummyOwner {}
                let ownerA = DummyOwner()
                let ownerB = DummyOwner()
                var ownerBNotified = 0
                wakeDriver.bind(owner: ownerA) {}
                wakeDriver.bind(owner: ownerB) { ownerBNotified += 1 }
                wakeDriver.unbind(owner: ownerA)
                wakeDriver.reset(at: 11.0)
                let outOfOrderUnbindSafe = (ownerBNotified == 1)

                // T31e: Reduce Motion disables follow, immediately locks to .identity on live toggle, and ignores updates.
                var rmCtrl = EnrollmentPreviewFollowController(reduceMotion: true)
                rmCtrl.reset(at: 0.0)
                _ = rmCtrl.updateFaceCenter(CGPoint(x: 0.85, y: 0.85), at: 0.1)
                let rmInitialIdentity = rmCtrl.currentTransform == .identity && rmCtrl.isSettled

                var toggleCtrl = EnrollmentPreviewFollowController(reduceMotion: false)
                toggleCtrl.reset(at: 0.0)
                _ = toggleCtrl.updateFaceCenter(CGPoint(x: 0.80, y: 0.75), at: 0.0)
                for step in 1...120 {
                    _ = toggleCtrl.advance(to: Double(step) / 120.0)
                }
                let movedBeforeToggle = toggleCtrl.currentTransform != .identity
                toggleCtrl.setReduceMotion(true, at: 1.5)
                let snappedOnReduceMotion = toggleCtrl.currentTransform == .identity && toggleCtrl.isSettled
                _ = toggleCtrl.updateFaceCenter(CGPoint(x: 0.85, y: 0.85), at: 1.6)
                _ = toggleCtrl.advance(to: 1.8)
                let stayedFixedUnderReduceMotion = toggleCtrl.currentTransform == .identity && toggleCtrl.isSettled
                toggleCtrl.setReduceMotion(false, at: 2.0)
                let cleanResumeFromCenter = toggleCtrl.currentTransform == .identity && toggleCtrl.isSettled

                // T31f: Adversarial transform clamp + NaN input resilience + VideoPreviewNSView rounded clip & teardown.
                let adversarial = EnrollmentPreviewFollowTransform(zoom: 1.0, offset: CGSize(width: 0.5, height: -0.5))
                let adversarialCovers = coversCard(adversarial, flipped: false) && coversCard(adversarial, flipped: true)
                var nanCtrl = EnrollmentPreviewFollowController(reduceMotion: false)
                nanCtrl.reset(at: 0.0)
                _ = nanCtrl.updateFaceCenter(CGPoint(x: CGFloat.nan, y: CGFloat.infinity), at: 0.1)
                let nanSafe = nanCtrl.currentTransform == .identity && nanCtrl.isSettled

                let previewDriver = EnrollmentPreviewFollowDriver(reduceMotion: false)
                previewDriver.reset(at: 0.0)
                previewDriver.updateFaceCenter(CGPoint(x: 0.80, y: 0.25), at: 0.0)
                for step in 1...120 {
                    _ = previewDriver.advance(to: Double(step) / 120.0)
                }
                let previewLayer = AVCaptureVideoPreviewLayer()
                let hostView = VideoPreviewNSView(frame: cardBounds)
                hostView.attach(
                    previewLayer: previewLayer,
                    followDriver: previewDriver,
                    zoomScale: 1.0,
                    cornerRadius: 28.0,
                    reduceMotion: false,
                    isBlurred: false
                )
                hostView.layout()
                let viewClipsRounded = (hostView.layer?.masksToBounds == true)
                    && (hostView.layer?.cornerRadius == 28.0)
                    && (hostView.layer?.cornerCurve == .continuous)
                let layerCoversView = previewLayer.frame.minX <= cardBounds.minX + 1e-4
                    && previewLayer.frame.maxX >= cardBounds.maxX - 1e-4
                    && previewLayer.frame.minY <= cardBounds.minY + 1e-4
                    && previewLayer.frame.maxY >= cardBounds.maxY - 1e-4
                let systemReduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                let layerReflectsFollowPolicy = systemReduceMotion
                    ? CATransform3DIsIdentity(previewLayer.transform)
                    : !CATransform3DIsIdentity(previewLayer.transform)
                hostView.attach(
                    previewLayer: previewLayer,
                    followDriver: previewDriver,
                    zoomScale: 1.0,
                    cornerRadius: 28.0,
                    reduceMotion: true,
                    isBlurred: false
                )
                let viewSnappedOnReduceMotion = CATransform3DIsIdentity(previewLayer.transform)
                hostView.teardown()

                // T31g: CaptureCoordinator wires `.previewFaceCenterChanged` only during active capture and smoothly recenters on `.saving`.
                let followTmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("recognizeme-follow-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: followTmp) }
                let followVault = TemplateVault(
                    vaultDirectoryURL: followTmp.appendingPathComponent("vault", isDirectory: true),
                    keychainService: "ryo.RecognizeMe.test.follow.vault",
                    keyStore: InMemoryTestKeyStore()
                )
                let followEscrow = EscrowSecretVault(
                    service: "ryo.RecognizeMe.test.follow.escrow",
                    account: "escrow",
                    keychainBackend: InMemoryKeychainBackend()
                )
                let followAdj = UnlockAdjudicator(
                    templateVault: followVault,
                    escrowVault: followEscrow,
                    calibrator: cal,
                    lockoutStore: InMemoryLockoutStore(),
                    reauthPolicy: .disabled
                )
                let followCoord = CaptureCoordinator(
                    initialStep: .capturing,
                    pipelineRuntime: RecognitionPipelineRuntime(adjudicator: followAdj),
                    externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend())
                )
                let coordT0 = CACurrentMediaTime()
                followCoord.previewFollowDriver.setReduceMotion(false, at: coordT0)
                followCoord.previewFollowDriver.reset(at: coordT0)
                followCoord.step = .capturing
                followCoord.phase = .centerCapture
                let runID = followCoord.activeRunID
                followCoord.handleEngineEvent(.previewFaceCenterChanged(CGPoint(x: 0.82, y: 0.50)), runID: runID)
                let coordAfterEvent = CACurrentMediaTime()
                for step in 1...120 {
                    _ = followCoord.previewFollowDriver.advance(to: coordAfterEvent + Double(step) / 120.0)
                }
                let coordTrackedDuringCapture = followCoord.previewFollowDriver.currentTransform.offset.width < -0.02
                followCoord.handleEngineEvent(.allRequiredBucketsCaptured(totalSampleCount: 25), runID: runID)
                // Subsequent face-center events in `.saving` are ignored while smooth recenter finishes.
                followCoord.handleEngineEvent(.previewFaceCenterChanged(CGPoint(x: 0.85, y: 0.85)), runID: runID)
                let coordSavingStart = max(coordAfterEvent + 1.0, CACurrentMediaTime())
                for step in 1...360 {
                    _ = followCoord.previewFollowDriver.advance(to: coordSavingStart + Double(step) / 120.0)
                }
                let coordRecenteredOnSaving = followCoord.previewFollowDriver.currentTransform == .identity
                    && followCoord.previewFollowDriver.isSettled
                followCoord.shutdown(reason: "t31_done")

                check(
                    "T31 Enrollment Preview Center Stage Follow (Deadzone, Zero Overshoot, Smooth Recenter, Rounded Clip & Reduce Motion)",
                    deadzoneRemainedIdentity
                        && directionSignsOK
                        && monotonicApproach
                        && maxStepDelta < 0.0025
                        && panWithinCeiling
                        && settledAfterApproach
                        && allFramesCoverCard
                        && offCenterJitterLocked
                        && heldDuringGrace
                        && recoveredWithoutJump
                        && recenterMonotonic
                        && recenterMaxStepDelta < 0.0025
                        && recenteredToIdentity
                        && wakeStepSmooth
                        && outOfOrderUnbindSafe
                        && rmInitialIdentity
                        && movedBeforeToggle
                        && snappedOnReduceMotion
                        && stayedFixedUnderReduceMotion
                        && cleanResumeFromCenter
                        && adversarialCovers
                        && nanSafe
                        && viewClipsRounded
                        && layerCoversView
                        && layerReflectsFollowPolicy
                        && viewSnappedOnReduceMotion
                        && coordTrackedDuringCapture
                        && coordRecenteredOnSaving,
                    "deadzone=\(deadzoneRemainedIdentity) dirs=\(directionSignsOK) mono=\(monotonicApproach) maxStep=\(String(format: "%.5f", maxStepDelta)) maxPan=\(String(format: "%.5f", maxObservedPan))(\(panWithinCeiling)) settled=\(settledAfterApproach) cover=\(allFramesCoverCard) offCenterLock=\(offCenterJitterLocked) grace=\(heldDuringGrace)/\(recoveredWithoutJump) recenterMono=\(recenterMonotonic)(maxStep=\(String(format: "%.5f", recenterMaxStepDelta)),id=\(recenteredToIdentity)) wake=\(wakeStepSmooth) unbind=\(outOfOrderUnbindSafe) rm=\(rmInitialIdentity)/\(movedBeforeToggle)/\(snappedOnReduceMotion)/\(stayedFixedUnderReduceMotion)/\(cleanResumeFromCenter) adv=\(adversarialCovers) nan=\(nanSafe) view=\(viewClipsRounded)/\(layerCoversView)/\(layerReflectsFollowPolicy)/\(viewSnappedOnReduceMotion) coord=\(coordTrackedDuringCapture)/\(coordRecenteredOnSaving)"
                )
            }
        }

        print("=== Summary: \(passCount) passed, \(failures.count) failed ===")
        return failures.isEmpty ? 0 : 1
    }

    private mutating func verifyLockoutRecovery(
        templateVault: TemplateVault, escrowVault: EscrowSecretVault, calibrator: ProbabilityCalibrator?, userID: UUID
    ) async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recognizeme-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let logURL = dir.appendingPathComponent("events.jsonl")
        let backend = InMemoryKeychainBackend()
        let store = KeychainLockoutStateStore(backend: backend)
        let migration = Mutex(KeychainLegacyMigrationOutcome.failed(failedItemCount: 1))
        var passwordConfirmation: @MainActor () async -> Bool = { true }
        func makeAgent(timeout: TimeInterval) -> LockScreenUnlockAgent {
            let adjudicator = UnlockAdjudicator(
                templateVault: templateVault, escrowVault: escrowVault, calibrator: calibrator, lockoutStore: store
            )
            return LockScreenUnlockAgent(
                configuration: LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false, startIslandController: false, publishSystemStatusSnapshots: false,
                    muteAudio: true, eventLogURL: logURL
                ),
                initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: timeout),
                pipelineRuntime: RecognitionPipelineRuntime(adjudicator: adjudicator),
                externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                sessionMonitor: LockScreenSessionMonitor(
                    deferInitialQuery: true, sessionLockedProvider: { false },
                    lockUIShowingProvider: { false }, screenSaverRunningProvider: { false }
                ),
                legacyKeychainMigrationHandler: { migration.withLock { $0 } },
                confirmResetPassword: { await passwordConfirmation() }
            )
        }
        let startup = makeAgent(timeout: 0)
        startup.start()
        await startup.waitForStartupReady()
        let failed = await startup.resetLockout()
        let failedClosed = startup.readinessState == .lockedOut(reason: .system)
            && !startup.sessionMonitor.isMonitoring && !startup.hasInstalledWorkspaceObservers
        migration.withLock { $0 = .alreadyCompleted }
        passwordConfirmation = { false }
        let denied = await startup.resetLockout()
        let untouched = backend.totalWriteOps == 0 && !startup.sessionMonitor.isMonitoring
        var overlapping: RecognizeMeIPCServerReply?
        passwordConfirmation = {
            overlapping = await startup.resetLockout()
            return true
        }
        let recovered = await startup.resetLockout()
        passwordConfirmation = { true }
        check("T32 startup recovery requires password, returns migration failure, and reinstalls both listeners",
              failed == .resetFailed(.startup) && failedClosed && denied == .resetFailed(.password) && untouched
                  && overlapping == .busy && recovered == .ok && startup.readinessState == .ready(enrolledUserCount: 1)
                  && startup.hasInstalledWorkspaceObservers && startup.sessionMonitor.isMonitoring)
        startup.stop()

        do {
            try store.save(PersistedLockoutState(consecutiveFailures: 2, lockoutReason: nil))
            let ordinary = makeAgent(timeout: 2700)
            ordinary.start()
            defer { ordinary.stop() }
            await ordinary.waitForStartupReady()
            let expired = ordinary.readinessState == .lockedOut(reason: .reauthTimeout)
            let previous = backend.snapshot()
            backend.failDPUpsert = true
            let writeFailure = await ordinary.resetLockout()
            let preserved = previous == backend.snapshot() && ordinary.readinessState == .lockedOut(reason: .system)
            backend.failDPUpsert = false
            let success = await ordinary.resetLockout()
            let persisted = try store.load()
            check("T33 expired reauthentication recovers only after a durable Keychain write",
                  expired && writeFailure == .resetFailed(.keychain) && preserved && success == .ok
                      && ordinary.readinessState == .ready(enrolledUserCount: 1)
                      && persisted?.consecutiveFailures == 0 && persisted?.lastManualAuthMonotonicSeconds != nil)
            let readCount = backend.totalReadOps
            for _ in 0..<1_000 { _ = await ordinary.pipelineRuntime.adjudicator.syncState() }
            check("T33b cached readiness performs no additional lockout Keychain reads",
                  backend.totalReadOps == readCount)
        } catch {
            check("T33 Keychain fixture", false, String(describing: error))
        }

        do {
            let url = templateVault.staticTemplateFileURL(for: userID)
            let original = try Data(contentsOf: url)
            try Data([0]).write(to: url, options: .atomic)
            defer { try? original.write(to: url, options: .atomic) }
            let agent = makeAgent(timeout: 0)
            agent.start()
            defer { agent.stop() }
            await agent.waitForStartupReady()
            let failure = agent.vaultLoadFailure
            let unavailable = agent.readinessState == .vaultUnavailable
                && failure?.recordCount == 1 && failure?.path == "Vault/template_*_static.enc"
            let adjudicator = agent.pipelineRuntime.adjudicator
            let blocked: Bool
            do { try await adjudicator.beginAuthenticationOperation(operationID: UUID()); blocked = false }
            catch { blocked = true }
            let deleted = await adjudicator.removeEnrolledTemplate(userID: userID)
            let preserved = try Data(contentsOf: url) == Data([0])
            check("An unreadable vault refuses a new deletion", !deleted && preserved)
            try original.write(to: url, options: .atomic)
            let stillCached = await adjudicator.syncState()
            await agent.refreshReadinessState(retryUnavailable: true)
            check("T34 vault read failure blocks matching and recovers the original face on explicit retry",
                  unavailable && blocked && stillCached == .vaultUnavailable && agent.vaultLoadFailure == nil
                      && agent.readinessState == .ready(enrolledUserCount: 1))
        } catch {
            check("T34 vault fixture", false, String(describing: error))
        }

        do {
            let fm = FileManager.default
            let missing = dir.appendingPathComponent("MissingVault")
            let vault = TemplateVault(vaultDirectoryURL: missing, keyStore: InMemoryTestKeyStore())
            let empty = try vault.loadAllUserRecords().isEmpty
            try Data([0]).write(to: missing)
            var directoryFailure: VaultLoadFailure?
            do { _ = try vault.loadAllUserRecords() } catch { directoryFailure = error }
            let orphan = UUID()
            let unreadable = templateVault.staticTemplateFileURL(for: orphan)
            try Data([0]).write(to: unreadable)
            defer { try? fm.removeItem(at: unreadable) }
            var recordFailure: VaultLoadFailure?
            do { _ = try templateVault.loadAllUserRecords() } catch { recordFailure = error }
            check("T34b missing vault, unreadable directory and partially readable enrollment are distinct",
                  empty && directoryFailure?.path == "Vault/" && recordFailure?.recordCount == 2
                      && recordFailure?.code == Int(errSecItemNotFound))
        } catch {
            check("T34b vault fixture", false, String(describing: error))
        }

        do {
            // A failed reset must preserve the durable counter. A successful reset clears it.
            for confirmed in [false, true] {
                for migrationOK in [false, true] {
                    for writeOK in [false, true] {
                        backend.failDPUpsert = false
                        try store.save(PersistedLockoutState(consecutiveFailures: 5, lockoutReason: .consecutiveFailures))
                        passwordConfirmation = { confirmed }
                        migration.withLock { $0 = migrationOK ? .alreadyCompleted : .failed(failedItemCount: 1) }
                        backend.failDPUpsert = !writeOK
                        let agent = makeAgent(timeout: 0)
                        agent.start()
                        await agent.waitForStartupReady()
                        let reply = await agent.resetLockout()
                        let success = confirmed && migrationOK && writeOK
                        let state = try store.load()
                        check("Reset confirmation=\(confirmed) migration=\(migrationOK) writable=\(writeOK)",
                              (reply == .ok) == success && state?.consecutiveFailures == (success ? 0 : 5)
                                  && (migrationOK || !agent.sessionMonitor.isMonitoring))
                        agent.stop()
                    }
                }
            }
            backend.failDPUpsert = false
            let url = templateVault.staticTemplateFileURL(for: userID)
            let original = try Data(contentsOf: url)
            defer { try? original.write(to: url, options: .atomic) }
            for size in [0, 1, 12, original.count / 2, original.count - 1] {
                try original.prefix(size).write(to: url, options: .atomic)
                do {
                    _ = try templateVault.loadAllUserRecords()
                    check("Truncated vault must report failure for size \(size)", false)
                } catch {
                    check("Truncated vault reports its category for size \(size)", error.recordCount == 1
                          && error.path == "Vault/template_*_static.enc")
                }
            }
        } catch {
            check("Generated recovery fixtures", false, String(describing: error))
        }

        do {
            let manifest = dir.appendingPathComponent("fixture-manifest.json")
            let calibrated = AntiSpoofModelManifest.defaultDeploymentThreshold
            for port in ["log_cosine", "liveness_score"] {
                for value in [calibrated.nextDown, calibrated, calibrated.nextUp] where port != "log_cosine" || value != calibrated {
                    let json: [String: Any] = ["schemaVersion": 1, "modelName": "fixture", "modelVersion": "1",
                        "artifact": "fixture", "sha256": "fixture", "deploymentThreshold": ["port": port, "threshold": value]]
                    try JSONSerialization.data(withJSONObject: json).write(to: manifest)
                    var rejectedManifest = false
                    do { _ = try AntiSpoofCoreMLProvider(manifestURL: manifest, auditLogURL: logURL) }
                    catch AntiSpoofProviderError.manifestMissingOrInvalid { rejectedManifest = true }
                    check("PAD port and threshold are pinned \(port) \(value)", rejectedManifest)
                }
            }
        } catch {
            check("PAD calibration fixture", false, String(describing: error))
        }

        RecognizeMeJSONLLogger.flush()
        let events = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        do {
            for dpFault in [false, true] {
                for legacyFault in [false, true] {
                    let keys = InMemoryKeychainBackend()
                    let vault = TemplateVault(vaultDirectoryURL: dir.appendingPathComponent(UUID().uuidString),
                                              keyStore: KeychainEnrollmentKeyStore(backend: keys))
                    let store = UnlockAdjudicator(templateVault: vault, escrowVault: EscrowSecretVault(keychainBackend: keys),
                                                  calibrator: calibrator, persistLockoutState: false)
                    let vector = [Float](repeating: 0.5, count: FacePrintOutput.embeddingDimension)
                    let sample = EnrollmentFeatureSample(direction: .center, embedding: vector, rawQualityScore: 1,
                                                         captureQuality: 1, detectionConfidence: 1)
                    _ = try await store.registerEnrolledTemplate(userID: userID, samples: [sample],
                                                                  providerID: "fixture", usedFewerAngles: true)
                    try await store.storeEscrowedSecret(Data([1]))
                    keys.failDPDelete = dpFault
                    keys.failLegacyDelete = legacyFault
                    let expected = !dpFault && !legacyFault
                    let face = await store.removeEnrolledTemplate(userID: userID)
                    let secret = await store.clearEscrowedSecret()
                    keys.failDPDelete = false
                    keys.failLegacyDelete = false
                    let retryFace = await store.removeEnrolledTemplate(userID: userID)
                    let retrySecret = await store.clearEscrowedSecret()
                    let remaining = try vault.loadAllUserRecords()
                    let items = keys.snapshot()
                    check("Vault deletion and retry DP fault=\(dpFault) legacy fault=\(legacyFault)",
                          face == expected && secret == expected && retryFace && retrySecret &&
                          remaining.isEmpty && items.dpItems.isEmpty && items.legacyItems.isEmpty)
                }
            }
        } catch {
            check("Vault deletion fixtures", false, String(describing: error))
        }
        let listenerEvents = events.split(separator: "\n").compactMap { line in
            try? JSONDecoder().decode(AgentTelemetryEvent.self, from: Data(line.utf8))
        }.filter { $0.event == "listeners_ready" }
        check("Listener readiness records a monotonic startup duration", !listenerEvents.isEmpty &&
              listenerEvents.allSatisfy { ($0.startupToListenersMs ?? -1) >= 0 && $0.elapsedSinceLockMs == nil })
        check("T35 diagnostic events identify each failed recovery stage",
              ["lockout_engaged", "reset_attempted", "result=reset.password", "result=reset.startup",
               "result=reset.keychain", "lockout_write_failed", "vault_load_failed", "vault_load_recovered",
               "result=ok"].allSatisfy(events.contains) && !events.contains(userID.uuidString))

        // T37: Post-update activation property test — transient startup Vault/Keychain storage faults
        // recover automatically via `syncState(retryUnavailable: true)` without requiring manual unlock;
        // missing calibrator reports `.disabled` (never silently `.ready`); and an exiting old PID
        // never clobbers a newer live PID's `agent-status.json`.
        do {
            for transientVaultFault in [false, true] {
                for transientLockoutFault in [false, true] {
                    let t37VaultDir = dir.appendingPathComponent("t37-\(UUID().uuidString)")
                    let t37Keys = InMemoryTestKeyStore()
                    let t37Vault = TemplateVault(vaultDirectoryURL: t37VaultDir, keyStore: t37Keys)
                    let t37Backend = InMemoryKeychainBackend()
                    let t37Escrow = EscrowSecretVault(keychainBackend: t37Backend)
                    let t37Lockout = KeychainLockoutStateStore(backend: t37Backend)
                    let sample = EnrollmentFeatureSample(
                        direction: .center,
                        embedding: [Float](repeating: 0.5, count: FacePrintOutput.embeddingDimension),
                        rawQualityScore: 1.0, captureQuality: 1.0, detectionConfidence: 1.0
                    )
                    let seedAdj = UnlockAdjudicator(
                        templateVault: t37Vault,
                        escrowVault: t37Escrow,
                        calibrator: calibrator,
                        lockoutStore: t37Lockout
                    )
                    _ = try await seedAdj.registerEnrolledTemplate(
                        userID: userID, samples: [sample], providerID: "t37", usedFewerAngles: true
                    )
                    try t37Escrow.storeSecret(Data("secret".utf8))

                    let staticURL = t37Vault.staticTemplateFileURL(for: userID)
                    let originalStatic = try Data(contentsOf: staticURL)
                    if transientVaultFault {
                        try Data([0]).write(to: staticURL, options: .atomic)
                    }
                    if transientLockoutFault {
                        t37Backend.failDPLoad = true
                    }

                    let adj = UnlockAdjudicator(
                        templateVault: t37Vault,
                        escrowVault: t37Escrow,
                        calibrator: calibrator,
                        lockoutStore: t37Lockout
                    )
                    await adj.updateRuntimePolicy(
                        maxConsecutiveFailures: 5,
                        templateEvolutionEnabled: false,
                        reauthTimeoutSeconds: 0
                    )
                    let initialSummary = await adj.readinessSummary()
                    let initialExpectedReady = !transientVaultFault && !transientLockoutFault
                    let initialOK = (initialSummary.readinessState == .ready(enrolledUserCount: 1)) == initialExpectedReady

                    // Clear transient post-update faults before next lock onset.
                    if transientVaultFault {
                        try originalStatic.write(to: staticURL, options: .atomic)
                    }
                    t37Backend.failDPLoad = false

                    let recovered = await adj.syncState(retryUnavailable: true)
                    check("T37 post-update transient fault recovery vault=\(transientVaultFault) lockout=\(transientLockoutFault)",
                          initialOK && recovered == .ready(enrolledUserCount: 1))
                }
            }

            // Missing calibrator MUST report `.disabled` (never `.ready`).
            let noCalAdj = UnlockAdjudicator(
                templateVault: templateVault,
                escrowVault: escrowVault,
                calibrator: nil,
                lockoutStore: store
            )
            await noCalAdj.updateRuntimePolicy(maxConsecutiveFailures: 5, templateEvolutionEnabled: false, reauthTimeoutSeconds: 0)
            let disabledState = await noCalAdj.syncState()
            check("T37b missing calibrator reports explicit .disabled state", disabledState == .disabled)

            // PID-ownership guard: an exiting pre-update PID must detect another live PID owns agent-status.json.
            let statusFile = dir.appendingPathComponent("t37-status.json")
            let livePID = getpid()
            let newerSnap = RecognizeMeAgentStatusSnapshot(agentPID: livePID, isAgentRunning: true, readinessState: "ready")
            _ = RecognizeMeSettingsStore.saveStatusSnapshot(newerSnap, to: statusFile, notify: false)
            let ownedByOtherLive = RecognizeMeSettingsStore.isStatusSnapshotOwnedByDifferentLivePID(
                at: statusFile,
                currentPID: livePID + 99_999
            )
            let ownedBySelf = RecognizeMeSettingsStore.isStatusSnapshotOwnedByDifferentLivePID(
                at: statusFile,
                currentPID: livePID
            )
            check("T37c stop() status PID guard protects newer live resident", ownedByOtherLive && !ownedBySelf)
        } catch {
            check("T37 post-update activation property fixture", false, String(describing: error))
        }

        // T38: Exhaustive macOS 27.3 System & App Protection Override + legacy Accessibility property test.
        // Verifies all 108 combinations of (osMode x allApps x legacyTrusted x loginwindowTarget x postEvent):
        //   1. Undetectable (`allApps == nil` on 27.3+) NEVER reports authorized (`permitsLockScreenControl == false`).
        //   2. macOS 27.3+ permits lock-screen control iff Bypass (`allApps == true`) AND `postEvent == true`.
        //   3. All 3 macOS 27.3 morphologies (Bypass / Choose Apps + loginwindow / Choose Apps without loginwindow)
        //      map to distinct Morphology values and accurate notice/guidance keys (including Ask-First unverifiable copy).
        //   4. Legacy macOS < 27.3 Accessibility has zero regression (`permitsLockScreenControl == legacyTrusted`).
        var t38Count = 0
        var t38OK = true
        var t38Detail = ""
        let optBools: [Bool?] = [nil, false, true]
        for is27_3 in [false, true] {
            for allApps in optBools {
                for legacy in [false, true] {
                    for target in optBools {
                        for postEvent in optBools {
                            let access = AgentSystemPermissions.evaluateControlAccess(
                                isMacOS27_3OrNewer: is27_3,
                                allApplicationsTrusted: allApps,
                                legacyProcessTrusted: legacy,
                                lockScreenTargetTrusted: target,
                                postEventAccess: postEvent
                            )
                            t38Count += 1
                            if !is27_3 {
                                let expectedMorph: LockScreenControlAccess.Morphology = legacy ? .legacyAuthorized : .legacyDenied
                                if access.scope != .legacyAccessibility
                                    || access.permitsLockScreenControl != legacy
                                    || access.morphology != expectedMorph
                                    || (access.protectionOverrideNoticeKey == nil) != legacy {
                                    t38OK = false
                                    t38Detail = "legacy regression legacy=\(legacy) access=\(access)"
                                }
                            } else {
                                let expectedPermit = (allApps == true && postEvent == true)
                                if access.permitsLockScreenControl != expectedPermit {
                                    t38OK = false
                                    t38Detail = "27.3 permit mismatch all=\(String(describing: allApps)) post=\(String(describing: postEvent)) got=\(access.permitsLockScreenControl)"
                                }
                                if allApps == nil {
                                    if access.scope != .undetermined || access.permitsLockScreenControl
                                        || access.morphology != .undetermined
                                        || access.protectionOverrideNoticeKey != "protectionOverride.unverified" {
                                        t38OK = false
                                        t38Detail = "undetectable failed open: \(access)"
                                    }
                                } else if allApps == true {
                                    let expectedMorph: LockScreenControlAccess.Morphology = (postEvent == true) ? .bypassAllApplications : .postingDenied
                                    if access.scope != .allApplications || access.morphology != expectedMorph {
                                        t38OK = false
                                        t38Detail = "bypass morphology mismatch post=\(String(describing: postEvent)) got=\(access.morphology)"
                                    }
                                } else {
                                    // allApps == false
                                    let anyTrusted = legacy || target == true
                                    if anyTrusted {
                                        if access.scope != .limitedApplications || access.permitsLockScreenControl {
                                            t38OK = false
                                            t38Detail = "limited scope mismatch: \(access)"
                                        }
                                        if postEvent == false {
                                            if access.morphology != .postingDenied || access.protectionOverrideNoticeKey != "protectionOverride.postingDenied" {
                                                t38OK = false
                                                t38Detail = "limited+postDenied mismatch: \(access)"
                                            }
                                        } else if target == true {
                                            if access.morphology != .chooseAppsWithLockScreenTarget
                                                || access.protectionOverrideNoticeKey != "protectionOverride.limited"
                                                || access.protectionOverrideGuidanceKey != "protectionOverride.limitedAskFirstUnverifiable" {
                                                t38OK = false
                                                t38Detail = "chooseApps+loginwindow mismatch: \(access)"
                                            }
                                        } else {
                                            if access.morphology != .chooseAppsWithoutLockScreenTarget
                                                || access.protectionOverrideNoticeKey != "protectionOverride.limited"
                                                || access.protectionOverrideGuidanceKey != "protectionOverride.guidance" {
                                                t38OK = false
                                                t38Detail = "chooseApps-noLoginwindow mismatch: \(access)"
                                            }
                                        }
                                    } else {
                                        if access.scope != .noCurrentAccess || access.morphology != .noAccess
                                            || access.protectionOverrideNoticeKey != "protectionOverride.noAccess" {
                                            t38OK = false
                                            t38Detail = "noAccess mismatch: \(access)"
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        // Malformed snapshot: `.allApplications` with `accessibilityTrusted == false` MUST fail closed as `.undetermined`.
        let malformedBypass = LockScreenControlAccess(
            scope: .allApplications, accessibilityTrusted: false, lockScreenTargetTrusted: nil, postEventAccess: true
        )
        let malformedOK = !malformedBypass.permitsLockScreenControl
            && malformedBypass.morphology == .undetermined
            && malformedBypass.protectionOverrideNoticeKey == "protectionOverride.unverified"
        check("T38 macOS 27.3 permission morphology & legacy Accessibility property test (\(t38Count) states + malformed)",
              t38OK && t38Count == 108 && malformedOK, t38Detail)
    }

    private mutating func verifyMultiProfileFastUserSwitching(calibrator: ProbabilityCalibrator?) async {
        nonisolated final class MultiProfileSessionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _state: CGSessionLockState = .unlocked
            private var _uiConfirmed = false
            private var _nowEpoch: TimeInterval = 1_760_000_000.0

            var state: CGSessionLockState {
                get { lock.withLock { _state } }
                set { lock.withLock { _state = newValue } }
            }
            var uiConfirmed: Bool {
                get { lock.withLock { _uiConfirmed } }
                set { lock.withLock { _uiConfirmed = newValue } }
            }
            var nowEpoch: TimeInterval {
                get { lock.withLock { _nowEpoch } }
                set { lock.withLock { _nowEpoch = newValue } }
            }
        }

        nonisolated final class ScriptedLockCameraFeed: LockScreenCameraFeeding, @unchecked Sendable {
            private let lock = NSLock()
            private var _isRunning = false
            private var _consumerBusy = false
            private var _rasterize = true
            private var _startCount = 0
            private var _stopCount = 0
            private var _failFirstStartsWith: [LockScreenCameraFeedError]
            private var _onFrame: (@Sendable (LockScreenCameraFrame) -> Void)?
            private let identity = CameraDeviceIdentity(
                uniqueID: "BUILTIN-FUS-CAM",
                localizedName: "FaceTime HD Camera",
                manufacturer: "Apple Inc.",
                modelID: "AppleH13",
                source: .builtIn
            )

            init(failFirstStartsWith: [LockScreenCameraFeedError] = []) {
                self._failFirstStartsWith = failFirstStartsWith
            }

            var isRunning: Bool { lock.withLock { _isRunning } }
            var activeCameraIdentity: CameraDeviceIdentity? { lock.withLock { _isRunning ? identity : nil } }
            var startCount: Int { lock.withLock { _startCount } }
            var stopCount: Int { lock.withLock { _stopCount } }

            func setConsumerBusy(_ busy: Bool) { lock.withLock { _consumerBusy = busy } }
            func setRasterizeCGImage(_ enabled: Bool) { lock.withLock { _rasterize = enabled } }

            func start(
                approvedExternalCamera: ExternalCameraMatchIdentity?,
                onFrame: @escaping @Sendable (LockScreenCameraFrame) -> Void,
                onCameraSelected: @escaping @Sendable (CameraDeviceIdentity) -> Void,
                onError: @escaping @Sendable (LockScreenCameraFeedError) -> Void
            ) {
                let queuedError: LockScreenCameraFeedError? = lock.withLock {
                    _startCount += 1
                    if !_failFirstStartsWith.isEmpty {
                        _isRunning = false
                        return _failFirstStartsWith.removeFirst()
                    }
                    _isRunning = true
                    _consumerBusy = false
                    _onFrame = onFrame
                    return nil
                }
                if let queuedError {
                    onError(queuedError)
                    return
                }
                onCameraSelected(identity)
            }

            func stop() {
                lock.withLock {
                    if _isRunning { _stopCount += 1 }
                    _isRunning = false
                    _consumerBusy = false
                    _onFrame = nil
                }
            }

            func emitFrame(_ image: CGImage, index: Int) -> Bool {
                let cb: (@Sendable (LockScreenCameraFrame) -> Void)? = lock.withLock {
                    guard _isRunning, !_consumerBusy else { return nil }
                    _consumerBusy = true
                    return _onFrame
                }
                guard let cb else { return false }
                cb(LockScreenCameraFrame(
                    image: image,
                    pixelBuffer: nil,
                    timestamp: CFAbsoluteTimeGetCurrent(),
                    frameIndex: index,
                    cameraSource: .builtIn,
                    cameraIdentity: identity,
                    mediaTimestamp: CACurrentMediaTime() + 0.05
                ))
                return true
            }
        }

        nonisolated final class T39FacePrintProvider: FacePrintModelProvider, @unchecked Sendable {
            let kind: FacePrintProviderKind = .coreMLArcFace
            let providerIdentifier: String = "t39-fus-provider"
            let inputSideLength: Int = 112
            let isAvailable: Bool = true
            private let lock = NSLock()
            private let baseVec: [Float]
            private var count = 0

            init(baseVec: [Float]) { self.baseVec = baseVec }

            func extractFacePrint(from crop: GrayscaleFaceCrop) throws -> FacePrintOutput {
                let idx = lock.withLock { count += 1; return count }
                var varied = baseVec
                varied[2] = Float(idx) * 0.02
                let (normed, _) = FacePrintVectorMath.l2Normalize(varied)
                return FacePrintOutput(
                    embedding: normed,
                    confidence: 0.94,
                    inferenceMilliseconds: 1.0,
                    providerID: providerIdentifier
                )
            }
        }

        nonisolated final class T39LiveAntiSpoofProvider: AntiSpoofingModelProvider, @unchecked Sendable {
            let modelIdentifier: String = "t39-mock-pad"
            let modelVersion: String = "1.0.0"
            let deploymentThreshold: Float = 0.53
            let inputSideLength: Int = 384
            let isAvailable: Bool = true

            func evaluateLiveness(
                grayscaleCrop384: GrayscaleFaceCrop,
                landmarks: FivePointFaceLandmarks?
            ) throws -> AntiSpoofModelOutput {
                var emb = [Float](repeating: 0, count: 256)
                emb[0] = 1.0
                return AntiSpoofModelOutput(livenessScore: 0.96, logCosine: 0.96, embedding256: emb)
            }
        }

        nonisolated final class ScriptedAgentAuthSession: LockScreenAuthenticationSessionRunning, @unchecked Sendable {
            private let inner: AuthenticationSession
            private let observation: VNFaceObservation

            init(inner: AuthenticationSession, observation: VNFaceObservation) {
                self.inner = inner
                self.observation = observation
            }

            func updateMinFaceSpanRatio(_ ratio: Double) { inner.updateMinFaceSpanRatio(ratio) }

            func start(
                operationID: UUID,
                onResult: @escaping @Sendable (IdentityMatchingResult) -> Void
            ) async -> Bool {
                await inner.start(operationID: operationID, onResult: onResult)
            }

            func submitLiveFrame(
                _ image: CGImage,
                timestamp: TimeInterval,
                cameraSource: CameraSourceKind
            ) async -> DualVerdictResult? {
                await inner.submitFrame(
                    image,
                    timestamp: timestamp,
                    precomputedObservation: observation,
                    precomputedCaptureQuality: 0.90,
                    cameraSource: cameraSource
                )
            }

            func cancel() async { await inner.cancel() }
        }

        func makeTest720pImage() -> CGImage {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = CGContext(
                data: nil,
                width: 1280,
                height: 720,
                bitsPerComponent: 8,
                bytesPerRow: 1280 * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            return ctx.makeImage()!
        }

        let sidePx = 0.32 * 720.0
        let normW = sidePx / 1280.0
        let normH = sidePx / 720.0
        let closeRect = CGRect(
            x: (1.0 - normW) * 0.5,
            y: (1.0 - normH) * 0.5,
            width: normW,
            height: normH
        )
        let testFrame = makeTest720pImage()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recognizeme-fus-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let enrolledVec: [Float] = {
            var v = [Float](repeating: 0, count: FacePrintOutput.embeddingDimension)
            v[0] = 1.0
            return v
        }()
        let testUserID = UUID()
        let expectedPasscode = "MainProfilePass123!"
        let grantedControl = LockScreenControlAccess(
            scope: .allApplications,
            accessibilityTrusted: true,
            lockScreenTargetTrusted: nil,
            postEventAccess: true
        )

        func makeEnrolledFixture(tag: String, initialLockout: PersistedLockoutState? = nil) async throws -> (
            adjudicator: UnlockAdjudicator,
            escrow: EscrowSecretVault,
            backend: InMemoryKeychainBackend,
            padAuditURL: URL
        ) {
            let subDir = dir.appendingPathComponent(tag, isDirectory: true)
            let vault = TemplateVault(vaultDirectoryURL: subDir.appendingPathComponent("Vault"), keyStore: InMemoryTestKeyStore())
            let backend = InMemoryKeychainBackend()
            let escrow = EscrowSecretVault(service: "ryo.RecognizeMe.test.fus.\(tag)", account: "escrow", keychainBackend: backend)
            try escrow.storeSecret(Data(expectedPasscode.utf8), label: "T39")
            let lockoutStore = KeychainLockoutStateStore(service: "ryo.RecognizeMe.test.fus.lockout.\(tag)", backend: backend)
            if let initialLockout {
                try lockoutStore.save(initialLockout)
            }
            let adj = UnlockAdjudicator(
                templateVault: vault,
                escrowVault: escrow,
                calibrator: calibrator,
                maxConsecutiveFailures: 5,
                lockoutStore: lockoutStore,
                reauthPolicy: .disabled
            )
            _ = try await adj.registerEnrolledTemplate(
                userID: testUserID,
                samples: [
                    EnrollmentFeatureSample(
                        direction: .center,
                        embedding: enrolledVec,
                        rawQualityScore: 0.94,
                        captureQuality: 0.92,
                        detectionConfidence: 0.99
                    ),
                ],
                providerID: "t39-fus-provider",
                usedFewerAngles: true,
                faceRole: .primary
            )
            return (adj, escrow, backend, subDir.appendingPathComponent("pad.jsonl"))
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        let dnc = DistributedNotificationCenter.default()

        // ---------------------------------------------------------------------
        // T39a: Switch Main -> Profile 2 (including racing lock before off-console) ->
        //       Ignore off-console noise -> Switch back to Main Lock Screen -> Face Unlock succeeds!
        // ---------------------------------------------------------------------
        do {
            let fix = try await makeEnrolledFixture(tag: "t39a")
            let logURL = dir.appendingPathComponent("t39a-events.jsonl")
            let sessionBox = MultiProfileSessionBox()
            let monitor = LockScreenSessionMonitor(
                lockDebounce: 0.01,
                unlockDebounce: 0.01,
                deferInitialQuery: true,
                sessionLockStateProvider: { sessionBox.state },
                lockUIShowingProvider: { sessionBox.uiConfirmed },
                confirmedLockUIShowingProvider: { sessionBox.uiConfirmed },
                screenSaverRunningProvider: { false },
                wallClockEpochProvider: { sessionBox.nowEpoch }
            )
            let mockCamera = ScriptedLockCameraFeed()
            let mockFocus = MockPasswordFocusChecker()
            let poster = RecordingKeystrokePoster()
            let injector = LockScreenPasswordInjector(
                escrowVault: fix.escrow,
                focusChecker: mockFocus,
                eventPoster: poster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0
            )
            let perms = AgentSystemPermissions(
                cameraAuthorizationProvider: { .authorized },
                controlAccessProvider: { grantedControl },
                loginItemStateProvider: { .enabled }
            )
            let agent = LockScreenUnlockAgent(
                configuration: LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false,
                    startIslandController: false,
                    publishSystemStatusSnapshots: false,
                    muteAudio: true,
                    lockAppearSettleSeconds: 0.01,
                    eventLogURL: logURL
                ),
                initialSettings: RecognizeMeSettings(delayUnlockAfterLock: true, reauthTimeoutSeconds: 0.0),
                preserveConfigurationLimits: true,
                pipelineRuntime: RecognitionPipelineRuntime(adjudicator: fix.adjudicator),
                externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                permissions: perms,
                passwordInjector: injector,
                cameraFeed: mockCamera,
                sessionMonitor: monitor,
                legacyKeychainMigrationHandler: { .alreadyCompleted },
                authenticationSessionFactory: { minSpan in
                    let inner = AuthenticationSession(
                        provider: T39FacePrintProvider(baseVec: enrolledVec),
                        adjudicator: fix.adjudicator,
                        antiSpoofingEvaluator: AntiSpoofingEvaluator(
                            modelProvider: T39LiveAntiSpoofProvider(),
                            auditLogURL: fix.padAuditURL
                        ),
                        minFaceSpanRatio: minSpan,
                        minDetectionConfidence: FaceProximityGeometry.defaultMinDetectionConfidence
                    )
                    return ScriptedAgentAuthSession(inner: inner, observation: VNFaceObservation(boundingBox: closeRect))
                }
            )
            defer {
                agent.stop()
                agent.islandController.stop()
            }

            agent.start()
            await agent.waitForStartupReady()

            // 1. User switches from Main profile to Profile 2:
            //    Simulate the worst-case race where `screenIsLocked` arrives briefly BEFORE `isOnConsole` flips to `false`.
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: true)
            sessionBox.uiConfirmed = true
            dnc.postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
            try? await Task.sleep(for: .milliseconds(60))

            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: false)
            wsnc.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            try? await Task.sleep(for: .milliseconds(80))

            let pausedOffConsole = !agent.isConsoleSessionActive && !agent.isScreenLocked && !mockCamera.isRunning
            let startsBeforeNoise = mockCamera.startCount

            // 2. While Profile 2 is active (`isOnConsole == false`), wake/lock notifications must not activate Main profile.
            dnc.postNotificationName(Notification.Name("com.apple.screenIsLocked"), object: nil, userInfo: nil, deliverImmediately: true)
            wsnc.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            try? await Task.sleep(for: .milliseconds(80))
            let quietWhileOffConsole = (mockCamera.startCount == startsBeforeNoise && !mockCamera.isRunning && !agent.isScreenLocked)

            // 3. Switch back from Profile 2 onto Main profile's Lock Screen -> MUST immediately start scanning & unlock!
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: true)
            sessionBox.uiConfirmed = true
            wsnc.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

            for _ in 0..<80 {
                if mockCamera.isRunning { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let cameraStartedOnSwitchBack = mockCamera.isRunning

            // Deliver matching quorum frames (must unlock via wakePassthrough without requiring 1.5 s walk-away!).
            var emitted = 0
            for idx in 0..<40 {
                if poster.submittedPassword != nil { break }
                if mockCamera.emitFrame(testFrame, index: idx) {
                    emitted += 1
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let unlockedOnSwitchBack = (poster.submittedPassword == expectedPasscode)

            // Confirm unlock transition clears cleanly.
            sessionBox.state = .unlocked
            sessionBox.uiConfirmed = false
            dnc.postNotificationName(Notification.Name("com.apple.screenIsUnlocked"), object: nil, userInfo: nil, deliverImmediately: true)
            try? await Task.sleep(for: .milliseconds(60))

            RecognizeMeJSONLLogger.flush()
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            let loggedResign = logText.contains("\"event\":\"console_session_resigned\"")
            let noFalseManualUnlockOnResign = !logText.contains("\"event\":\"unlocked_manually\"")
            let loggedSwitchBackWakePassthrough = logText.contains("console_session_became_active_locked")
                && logText.contains("gateMode=wakePassthrough")

            check(
                "T39a Multi-Profile Fast User Switching: Off-Console Pause + Switch-Back Face Unlock",
                pausedOffConsole
                    && quietWhileOffConsole
                    && cameraStartedOnSwitchBack
                    && unlockedOnSwitchBack
                    && loggedResign
                    && noFalseManualUnlockOnResign
                    && loggedSwitchBackWakePassthrough,
                "paused=\(pausedOffConsole) quiet=\(quietWhileOffConsole) camStarted=\(cameraStartedOnSwitchBack) unlocked=\(unlockedOnSwitchBack) emitted=\(emitted) resign=\(loggedResign) noFalseManual=\(noFalseManualUnlockOnResign) switchBackLog=\(loggedSwitchBackWakePassthrough)"
            )
        } catch {
            check("T39a Multi-Profile Fast User Switching fixture", false, String(describing: error))
        }

        // ---------------------------------------------------------------------
        // T39b: Transient Console-Handover `postEventAccess` & Camera Interruption Recovery
        // ---------------------------------------------------------------------
        do {
            let fix = try await makeEnrolledFixture(tag: "t39b")
            let logURL = dir.appendingPathComponent("t39b-events.jsonl")
            let sessionBox = MultiProfileSessionBox()
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: false)
            let monitor = LockScreenSessionMonitor(
                lockDebounce: 0.01,
                unlockDebounce: 0.01,
                deferInitialQuery: false,
                sessionLockStateProvider: { sessionBox.state },
                lockUIShowingProvider: { sessionBox.uiConfirmed },
                confirmedLockUIShowingProvider: { sessionBox.uiConfirmed },
                screenSaverRunningProvider: { false },
                wallClockEpochProvider: { sessionBox.nowEpoch }
            )
            // First 2 control-access reads return transient `postEventAccess: false` before WindowServer settles.
            let controlReads = Mutex<Int>(0)
            let settlingPerms = AgentSystemPermissions(
                cameraAuthorizationProvider: { .authorized },
                controlAccessProvider: {
                    let n = controlReads.withLock { v -> Int in v += 1; return v }
                    if n <= 3 {
                        return LockScreenControlAccess(
                            scope: .allApplications,
                            accessibilityTrusted: true,
                            lockScreenTargetTrusted: nil,
                            postEventAccess: false
                        )
                    }
                    return grantedControl
                },
                loginItemStateProvider: { .enabled }
            )
            // First camera start fails with `.sessionInterrupted` during `cameracaptured` UID handover; retry succeeds.
            let flakyCamera = ScriptedLockCameraFeed(failFirstStartsWith: [.sessionInterrupted])
            let mockFocus = MockPasswordFocusChecker()
            let poster = RecordingKeystrokePoster()
            let injector = LockScreenPasswordInjector(
                escrowVault: fix.escrow,
                focusChecker: mockFocus,
                eventPoster: poster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0
            )
            let agent = LockScreenUnlockAgent(
                configuration: LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false,
                    startIslandController: false,
                    publishSystemStatusSnapshots: false,
                    muteAudio: true,
                    lockAppearSettleSeconds: 0.01,
                    eventLogURL: logURL
                ),
                initialSettings: RecognizeMeSettings(delayUnlockAfterLock: true, reauthTimeoutSeconds: 0.0),
                preserveConfigurationLimits: true,
                pipelineRuntime: RecognitionPipelineRuntime(adjudicator: fix.adjudicator),
                externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                permissions: settlingPerms,
                passwordInjector: injector,
                cameraFeed: flakyCamera,
                sessionMonitor: monitor,
                legacyKeychainMigrationHandler: { .alreadyCompleted },
                authenticationSessionFactory: { minSpan in
                    let inner = AuthenticationSession(
                        provider: T39FacePrintProvider(baseVec: enrolledVec),
                        adjudicator: fix.adjudicator,
                        antiSpoofingEvaluator: AntiSpoofingEvaluator(
                            modelProvider: T39LiveAntiSpoofProvider(),
                            auditLogURL: fix.padAuditURL
                        ),
                        minFaceSpanRatio: minSpan,
                        minDetectionConfidence: FaceProximityGeometry.defaultMinDetectionConfidence
                    )
                    return ScriptedAgentAuthSession(inner: inner, observation: VNFaceObservation(boundingBox: closeRect))
                }
            )
            defer {
                agent.stop()
                agent.islandController.stop()
            }

            agent.start()
            await agent.waitForStartupReady()
            let startedDormantOffConsole = !agent.isConsoleSessionActive && !agent.isScreenLocked

            // Switch back onto Main profile's Lock Screen.
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: true)
            sessionBox.uiConfirmed = true
            wsnc.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)

            // Wait through transient postEventAccess poll + 250 ms camera handover retry.
            for _ in 0..<120 {
                if flakyCamera.isRunning { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let recoveredCamera = flakyCamera.isRunning && flakyCamera.startCount >= 2

            for idx in 0..<40 {
                if poster.submittedPassword != nil { break }
                _ = flakyCamera.emitFrame(testFrame, index: idx)
                try? await Task.sleep(for: .milliseconds(25))
            }
            let unlockedAfterRecovery = (poster.submittedPassword == expectedPasscode)

            RecognizeMeJSONLLogger.flush()
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            let loggedRetry = logText.contains("\"event\":\"camera_transient_retry_scheduled\"")

            check(
                "T39b Console-Handover Transient postEventAccess & Camera Interruption Recovery",
                startedDormantOffConsole && recoveredCamera && unlockedAfterRecovery && loggedRetry,
                "dormant=\(startedDormantOffConsole) recoveredCam=\(recoveredCamera)(starts=\(flakyCamera.startCount)) unlocked=\(unlockedAfterRecovery) retryLogged=\(loggedRetry)"
            )
        } catch {
            check("T39b Console-Handover recovery fixture", false, String(describing: error))
        }

        // ---------------------------------------------------------------------
        // T39c: Off-Console Resign Preserves Lockout; Touch ID Direct Switch-Back Resets Lockout
        // ---------------------------------------------------------------------
        do {
            let fix = try await makeEnrolledFixture(
                tag: "t39c",
                initialLockout: PersistedLockoutState(consecutiveFailures: 5, lockoutReason: .consecutiveFailures)
            )
            let logURL = dir.appendingPathComponent("t39c-events.jsonl")
            let sessionBox = MultiProfileSessionBox()
            sessionBox.state = .unlocked
            let monitor = LockScreenSessionMonitor(
                lockDebounce: 0.01,
                unlockDebounce: 0.01,
                deferInitialQuery: true,
                sessionLockStateProvider: { sessionBox.state },
                lockUIShowingProvider: { sessionBox.uiConfirmed },
                confirmedLockUIShowingProvider: { sessionBox.uiConfirmed },
                screenSaverRunningProvider: { false },
                wallClockEpochProvider: { sessionBox.nowEpoch }
            )
            let agent = LockScreenUnlockAgent(
                configuration: LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false,
                    startIslandController: false,
                    publishSystemStatusSnapshots: false,
                    muteAudio: true,
                    eventLogURL: logURL
                ),
                initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 0.0),
                preserveConfigurationLimits: true,
                pipelineRuntime: RecognitionPipelineRuntime(adjudicator: fix.adjudicator),
                externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                permissions: AgentSystemPermissions(
                    cameraAuthorizationProvider: { .authorized },
                    controlAccessProvider: { grantedControl },
                    loginItemStateProvider: { .enabled }
                ),
                cameraFeed: ScriptedLockCameraFeed(),
                sessionMonitor: monitor,
                legacyKeychainMigrationHandler: { .alreadyCompleted }
            )
            defer {
                agent.stop()
                agent.islandController.stop()
            }

            agent.start()
            await agent.waitForStartupReady()
            let lockedOutInitially = (await fix.adjudicator.syncState() == .lockedOut(reason: .consecutiveFailures))

            // Switch away to Profile 2: lockout MUST remain intact (never reset by resigning console!).
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: false)
            wsnc.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            try? await Task.sleep(for: .milliseconds(60))
            let lockoutPreservedOffConsole = (await fix.adjudicator.syncState() == .lockedOut(reason: .consecutiveFailures))

            // Switch back directly into unlocked Main desktop (e.g. Touch ID Fast User Switching):
            // manual authentication occurred during switch -> lockout resets cleanly!
            sessionBox.state = .unlocked
            wsnc.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
            for _ in 0..<40 {
                if await fix.adjudicator.syncState() == .ready(enrolledUserCount: 1) { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let readyAfterDirectTouchIDSwitch = (await fix.adjudicator.syncState() == .ready(enrolledUserCount: 1))

            RecognizeMeJSONLLogger.flush()
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            let loggedManualReset = logText.contains("\"event\":\"console_session_became_active_unlocked\"")
                && logText.contains("manualAuthReset=true")

            check(
                "T39c Fast User Switching Lockout Preservation on Resign & Manual-Auth Reset on Direct Unlocked Return",
                lockedOutInitially && lockoutPreservedOffConsole && readyAfterDirectTouchIDSwitch && loggedManualReset,
                "initial=\(lockedOutInitially) preservedOffConsole=\(lockoutPreservedOffConsole) readyAfterReturn=\(readyAfterDirectTouchIDSwitch) log=\(loggedManualReset)"
            )
        } catch {
            check("T39c Fast User Switching lockout fixture", false, String(describing: error))
        }

        // ---------------------------------------------------------------------
        // T39d: Cross-Profile Global `notifyd` Clobber Resilience & Off-Console Injector Fail-Closed
        // ---------------------------------------------------------------------
        do {
            let clobberedChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: { true },
                isLockUIShowingProvider: { false }, // Clobbered to `0` by Profile 2's loginwindow in global notifyd!
                isScreenSaverRunningProvider: { false },
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: { .focusedSecureField(ownerPID: 428) }
            )
            let recoveredFromNotifydClobber = clobberedChecker.isLockUIShowing()

            let realSaverChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: { true },
                isLockUIShowingProvider: { false },
                isScreenSaverRunningProvider: { true }, // Real ScreenSaver is running!
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: { .focusedSecureField(ownerPID: 428) }
            )
            let respectsRealScreenSaver = !realSaverChecker.isLockUIShowing()

            let offConsoleChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: {
                    LockScreenSessionMonitor.evaluateSessionLocked(
                        state: .offConsole,
                        nowEpoch: 1_760_000_000.0,
                        confirmedLockUIShowing: { true }
                    )
                },
                isLockUIShowingProvider: { false },
                isScreenSaverRunningProvider: { false },
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: { .focusedSecureField(ownerPID: 428) }
            )
            let offConsoleBackend = InMemoryKeychainBackend()
            let offConsoleEscrow = EscrowSecretVault(
                service: "ryo.RecognizeMe.test.fus.offconsole",
                account: "escrow",
                keychainBackend: offConsoleBackend
            )
            try offConsoleEscrow.storeSecret(Data("ShouldNeverRead!".utf8), label: "T39d")
            let readsBeforeOffConsole = offConsoleBackend.totalReadOps
            let offConsolePoster = RecordingKeystrokePoster()
            let offConsoleInjector = LockScreenPasswordInjector(
                escrowVault: offConsoleEscrow,
                focusChecker: offConsoleChecker,
                eventPoster: offConsolePoster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0
            )
            let mockAdj = MockUnlockAdjudicator()
            let opID = UUID()
            let receipt = UnlockAuthorizationReceipt(
                receiptID: UUID(),
                operationID: opID,
                userID: testUserID,
                issuedAt: Date(),
                issuedAtMonotonicSeconds: RecognizeMeMonotonicClock.continuousSeconds(),
                escrowKeyTag: offConsoleEscrow.escrowKeyTag
            )
            await mockAdj.recordUnlocked(receipt)
            let offConsoleOutcome = await offConsoleInjector.redeemAndInject(receipt: receipt, adjudicator: mockAdj)
            let abortedOffConsole = (offConsoleOutcome == .aborted(.sessionNotLocked))
            let zeroOffConsoleKeychainReads = (offConsoleBackend.totalReadOps == readsBeforeOffConsole)
            let zeroOffConsoleEvents = offConsolePoster.recordedEvents.isEmpty

            // Also verify injection SUCCEEDS under clobbered notifyd (zero `.lockUINotReady` abort!).
            let clobberPoster = RecordingKeystrokePoster()
            let clobberInjector = LockScreenPasswordInjector(
                escrowVault: offConsoleEscrow,
                focusChecker: clobberedChecker,
                eventPoster: clobberPoster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0
            )
            let opID2 = UUID()
            let receipt2 = UnlockAuthorizationReceipt(
                receiptID: UUID(),
                operationID: opID2,
                userID: testUserID,
                issuedAt: Date(),
                issuedAtMonotonicSeconds: RecognizeMeMonotonicClock.continuousSeconds(),
                escrowKeyTag: offConsoleEscrow.escrowKeyTag
            )
            await mockAdj.recordUnlocked(receipt2)
            let clobberOutcome = await clobberInjector.redeemAndInject(receipt: receipt2, adjudicator: mockAdj)
            let injectedUnderNotifydClobber: Bool = {
                if case .injected = clobberOutcome { return clobberPoster.submittedPassword == "ShouldNeverRead!" }
                return false
            }()

            check(
                "T39d Cross-Profile notifyd Clobber Recovery & Off-Console Injector Fail-Closed",
                recoveredFromNotifydClobber
                    && respectsRealScreenSaver
                    && !offConsoleChecker.isLockUIShowing()
                    && abortedOffConsole
                    && zeroOffConsoleKeychainReads
                    && zeroOffConsoleEvents
                    && injectedUnderNotifydClobber,
                "clobberRecover=\(recoveredFromNotifydClobber) saverRespected=\(respectsRealScreenSaver) offConsoleAborted=\(abortedOffConsole) zeroKC=\(zeroOffConsoleKeychainReads) zeroEvents=\(zeroOffConsoleEvents) injectedUnderClobber=\(injectedUnderNotifydClobber)"
            )
        } catch {
            check("T39d Cross-Profile injector fixture", false, String(describing: error))
        }

        // ---------------------------------------------------------------------
        // T39e (Issue #20): Off-Console Display Sleep Reset, Coalesced Menu Bar FUS Unlocked Return,
        //       Transient noEscrowedSecret Self-Healing & Subsequent Face Unlock Recovery
        // ---------------------------------------------------------------------
        do {
            let fix = try await makeEnrolledFixture(tag: "t39e")
            let logURL = dir.appendingPathComponent("t39e-events.jsonl")
            let sessionBox = MultiProfileSessionBox()
            sessionBox.state = .unlocked
            let displayAsleepFlag = Mutex<Bool>(false)

            let monitor = LockScreenSessionMonitor(
                lockDebounce: 0.01,
                unlockDebounce: 0.01,
                deferInitialQuery: true,
                sessionLockStateProvider: { sessionBox.state },
                lockUIShowingProvider: { sessionBox.uiConfirmed },
                confirmedLockUIShowingProvider: { sessionBox.uiConfirmed },
                screenSaverRunningProvider: { false },
                wallClockEpochProvider: { sessionBox.nowEpoch },
                displayAsleepProvider: { displayAsleepFlag.withLock { $0 } }
            )
            let mockCamera = ScriptedLockCameraFeed()
            let mockFocus = MockPasswordFocusChecker()
            let poster = RecordingKeystrokePoster()
            let injector = LockScreenPasswordInjector(
                escrowVault: fix.escrow,
                focusChecker: mockFocus,
                eventPoster: poster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0
            )
            let agent = LockScreenUnlockAgent(
                configuration: LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false,
                    startIslandController: false,
                    publishSystemStatusSnapshots: false,
                    muteAudio: true,
                    lockAppearSettleSeconds: 0.01,
                    eventLogURL: logURL
                ),
                initialSettings: RecognizeMeSettings(delayUnlockAfterLock: false, reauthTimeoutSeconds: 0.0),
                preserveConfigurationLimits: true,
                pipelineRuntime: RecognitionPipelineRuntime(adjudicator: fix.adjudicator),
                externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: InMemoryKeychainBackend()),
                permissions: AgentSystemPermissions(
                    cameraAuthorizationProvider: { .authorized },
                    controlAccessProvider: { grantedControl },
                    loginItemStateProvider: { .enabled }
                ),
                passwordInjector: injector,
                cameraFeed: mockCamera,
                sessionMonitor: monitor,
                legacyKeychainMigrationHandler: { .alreadyCompleted },
                authenticationSessionFactory: { minSpan in
                    let inner = AuthenticationSession(
                        provider: T39FacePrintProvider(baseVec: enrolledVec),
                        adjudicator: fix.adjudicator,
                        antiSpoofingEvaluator: AntiSpoofingEvaluator(
                            modelProvider: T39LiveAntiSpoofProvider(),
                            auditLogURL: fix.padAuditURL
                        ),
                        minFaceSpanRatio: minSpan,
                        minDetectionConfidence: FaceProximityGeometry.defaultMinDetectionConfidence
                    )
                    return ScriptedAgentAuthSession(inner: inner, observation: VNFaceObservation(boundingBox: closeRect))
                }
            )
            defer {
                agent.stop()
                agent.islandController.stop()
            }

            agent.start()
            await agent.waitForStartupReady()
            let initialReady = (agent.readinessState == .ready(enrolledUserCount: 1))

            // 1. Switch to Profile 2 (off-console, Profile 1 locked in background) and display sleeps while off-console.
            //    Also simulate transient Keychain escrow miss during off-console handover.
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: false)
            agent.handleWorkspaceSessionResignedActive()
            displayAsleepFlag.withLock { $0 = true }
            monitor.markDisplayAsleepForSleepNotification()
            let displayMarkedAsleep = monitor.isDisplayAsleep

            // Profile 2 is active and does NOT have RecognizeMe: Profile 1 camera must NEVER start and failure counters stay 0.
            let cameraNeverStartedOffConsole = (!mockCamera.isRunning && mockCamera.startCount == 0)
            let countersBeforeReturn = await fix.adjudicator.counters()

            // Simulate transient escrow unavailability (`readinessSummary` observes `hasSecret() == false` -> `.noEscrowedSecret`);
            // `UnlockAdjudicator` must NOT permanently cache `false`, so once Keychain unlocks again `syncState()` self-heals!
            try fix.escrow.clearSecret()
            await agent.refreshReadinessState(forcePublish: false, retryUnavailable: true)
            let transientNoEscrow = (agent.readinessState == .noEscrowedSecret)
            try fix.escrow.storeSecret(Data(expectedPasscode.utf8), label: "T39e Recovered Escrow")
            let healedOnSyncState = (await fix.adjudicator.syncState() == .ready(enrolledUserCount: 1))

            // 2. Display is now awake when console ownership returns via `kCGNotifyGUIConsoleSessionChanged` (`isWake: false`)
            //    to an already-locked session -> `monitor.isDisplayAsleep` MUST clear and calibration timer MUST resume!
            displayAsleepFlag.withLock { $0 = false }
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: true)
            sessionBox.uiConfirmed = true
            monitor.handleConsoleSessionTransition(isWake: false)
            let displayAsleepClearedOnConsoleNotify = !monitor.isDisplayAsleep && monitor.isLockedTimerRunning

            // 3. Return directly to an unlocked Profile 1 desktop via Menu Bar Fast User Switching (coalesced resign+becomeActive):
            //    `handleWorkspaceSessionBecameActive()` must clear stale state, recover readiness to `.ready`, and
            //    NOT leave the agent stuck in `.noEscrowedSecret` or stale off-console state!
            sessionBox.state = .unlocked
            sessionBox.uiConfirmed = false
            monitor.recalibrateNow()
            agent.handleWorkspaceSessionBecameActive()
            for _ in 0..<40 {
                if agent.readinessState == .ready(enrolledUserCount: 1) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let recoveredReadyAfterUnlockedFUS = (agent.readinessState == .ready(enrolledUserCount: 1))

            // 4. Subsequent normal lock on Profile 1 must start camera and complete Face Unlock cleanly!
            sessionBox.state = CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: sessionBox.nowEpoch, isOnConsole: true)
            sessionBox.uiConfirmed = true
            monitor.recalibrateNow()
            for _ in 0..<40 {
                if mockCamera.isRunning { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let camStartedOnNextLock = mockCamera.isRunning
            for idx in 0..<40 {
                if poster.submittedPassword != nil { break }
                _ = mockCamera.emitFrame(testFrame, index: idx)
                try? await Task.sleep(for: .milliseconds(25))
            }
            let unlockedOnNextLock = (poster.submittedPassword == expectedPasscode)
            let countersAfterReturn = await fix.adjudicator.counters()
            let noBurnedFailures = (countersBeforeReturn.totalNoMatch == 0 && countersAfterReturn.totalNoMatch == 0)

            check(
                "T39e Issue #20 Off-Console Sleep Reset, Coalesced Unlocked FUS Return, Transient Escrow Recovery & Subsequent Unlock",
                initialReady
                    && displayMarkedAsleep
                    && cameraNeverStartedOffConsole
                    && transientNoEscrow
                    && healedOnSyncState
                    && displayAsleepClearedOnConsoleNotify
                    && recoveredReadyAfterUnlockedFUS
                    && camStartedOnNextLock
                    && unlockedOnNextLock
                    && noBurnedFailures,
                "init=\(initialReady) asleep=\(displayMarkedAsleep) offCam=\(cameraNeverStartedOffConsole) transientNoEscrow=\(transientNoEscrow) healedSync=\(healedOnSyncState) sleepCleared=\(displayAsleepClearedOnConsoleNotify) unlockedFUS=\(recoveredReadyAfterUnlockedFUS) nextCam=\(camStartedOnNextLock) unlocked=\(unlockedOnNextLock) noBurn=\(noBurnedFailures)"
            )
        } catch {
            check("T39e Issue #20 FUS recovery fixture", false, String(describing: error))
        }

        // ---------------------------------------------------------------------
        // T39f (Issue #20): FUS / Global `notifyd` Focus-Handoff Bounded Settle & Fail-Closed Guards
        // ---------------------------------------------------------------------
        do {
            let focusBackend = InMemoryKeychainBackend()
            let focusEscrow = EscrowSecretVault(
                service: "ryo.RecognizeMe.test.issue20.focus",
                account: "escrow.v1",
                keychainBackend: focusBackend
            )
            try focusEscrow.storeSecret(Data("FocusSettlePass!".utf8), label: "T39f")
            let mockAdj = MockUnlockAdjudicator()

            // 1. Focus lands on `loginwindow` after 3 polls (~45 ms) while `isLockUIShowing == true` -> succeeds!
            let delayedPolls = Mutex<Int>(0)
            let delayedChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: { true },
                isLockUIShowingProvider: { true },
                isScreenSaverRunningProvider: { false },
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: {
                    let n = delayedPolls.withLock { $0 += 1; return $0 }
                    return n <= 3
                        ? .notFocused(.noFocusedElement, detail: "fus_focus_handoff")
                        : .focusedSecureField(ownerPID: 428)
                }
            )
            let delayedPoster = RecordingKeystrokePoster()
            let delayedInjector = LockScreenPasswordInjector(
                escrowVault: focusEscrow,
                focusChecker: delayedChecker,
                eventPoster: delayedPoster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0,
                focusSettleTimeoutMilliseconds: 250.0
            )
            let preflightAllowedDelayed = delayedInjector.preflightFocusCheck(allowPendingLockUI: true).isReadyForInjection
            let opDelayed = UUID()
            let receiptDelayed = UnlockAuthorizationReceipt(
                receiptID: UUID(),
                operationID: opDelayed,
                userID: testUserID,
                issuedAt: Date(),
                issuedAtMonotonicSeconds: RecognizeMeMonotonicClock.continuousSeconds(),
                escrowKeyTag: focusEscrow.escrowKeyTag
            )
            await mockAdj.recordUnlocked(receiptDelayed)
            let delayedOutcome = await delayedInjector.redeemAndInject(receipt: receiptDelayed, adjudicator: mockAdj)
            let delayedInjected: Bool = {
                if case .injected = delayedOutcome { return delayedPoster.submittedPassword == "FocusSettlePass!" }
                return false
            }()

            // 2. Persistent `.noFocusedElement` past timeout MUST fail closed with ZERO Keychain reads & ZERO typed chars!
            let stuckChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: { true },
                isLockUIShowingProvider: { true },
                isScreenSaverRunningProvider: { false },
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: { .notFocused(.noFocusedElement, detail: "never_focused") }
            )
            let stuckPoster = RecordingKeystrokePoster()
            let stuckInjector = LockScreenPasswordInjector(
                escrowVault: focusEscrow,
                focusChecker: stuckChecker,
                eventPoster: stuckPoster,
                interCharacterDelayMilliseconds: 0.0,
                preReturnDelayMilliseconds: 0.0,
                postWakeSettleMilliseconds: 0.0,
                initialLockUISettleMilliseconds: 0.0,
                revealPasswordFieldBeforeTyping: false,
                revealFieldSettleMilliseconds: 0.0,
                postDeleteSettleMilliseconds: 0.0,
                focusSettleTimeoutMilliseconds: 60.0
            )
            let readsBeforeStuck = focusBackend.totalReadOps
            let opStuck = UUID()
            let receiptStuck = UnlockAuthorizationReceipt(
                receiptID: UUID(),
                operationID: opStuck,
                userID: testUserID,
                issuedAt: Date(),
                issuedAtMonotonicSeconds: RecognizeMeMonotonicClock.continuousSeconds(),
                escrowKeyTag: focusEscrow.escrowKeyTag
            )
            await mockAdj.recordUnlocked(receiptStuck)
            let stuckOutcome = await stuckInjector.redeemAndInject(receipt: receiptStuck, adjudicator: mockAdj)
            let stuckAbortedCleanly = (stuckOutcome == .aborted(.focusLostBeforeInjection)
                && focusBackend.totalReadOps == readsBeforeStuck
                && stuckPoster.submittedPassword == nil)

            // 3. Untrusted focused element or `.userAlreadyTyping` MUST STILL abort immediately at preflight (zero deferral)!
            let untrustedChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: { true },
                isLockUIShowingProvider: { true },
                isScreenSaverRunningProvider: { false },
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: { .notFocused(.focusedElementNotSecureTextField, detail: "untrusted_pid") }
            )
            let untrustedInjector = LockScreenPasswordInjector(escrowVault: focusEscrow, focusChecker: untrustedChecker, eventPoster: RecordingKeystrokePoster())
            let untrustedRejectedImmediately = !untrustedInjector.preflightFocusCheck(allowPendingLockUI: true).isReadyForInjection

            let typingChecker = SystemPasswordFocusChecker(
                requireLockedSession: true,
                allowSelfProcessForTesting: false,
                permitsControlProvider: { true },
                isSessionLockedProvider: { true },
                isLockUIShowingProvider: { true },
                isScreenSaverRunningProvider: { false },
                interactiveModifiersProvider: { [] },
                secondsSinceHardwareKeyDownProvider: { 10.0 },
                focusedSecureFieldOverrideForTesting: { .notFocused(.userAlreadyTyping, detail: "manual_chars") }
            )
            let typingInjector = LockScreenPasswordInjector(escrowVault: focusEscrow, focusChecker: typingChecker, eventPoster: RecordingKeystrokePoster())
            let typingRejectedImmediately = !typingInjector.preflightFocusCheck(allowPendingLockUI: true).isReadyForInjection

            check(
                "T39f Issue #20 FUS Focus-Handoff Bounded Settle & Untrusted/Typing Fail-Closed Guards",
                preflightAllowedDelayed
                    && delayedInjected
                    && stuckAbortedCleanly
                    && untrustedRejectedImmediately
                    && typingRejectedImmediately,
                "preflight=\(preflightAllowedDelayed) delayedInjected=\(delayedInjected) stuckFailClosed=\(stuckAbortedCleanly) untrustedRejected=\(untrustedRejectedImmediately) typingRejected=\(typingRejectedImmediately)"
            )
        } catch {
            check("T39f Issue #20 focus settle fixture", false, String(describing: error))
        }

        // T40 (Issue #21): Island presentation failure reason codes (geometry / cgs_space / panel),
        // PROLED XDR Center HUD + compact cutout geometry, diagnostic export, and zero CGS space leaks.
        do {
            let issue21Dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("recognizeme-issue21-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: issue21Dir) }
            try FileManager.default.createDirectory(at: issue21Dir, withIntermediateDirectories: true)

            // 1. Traditional notched MacBook (`1470x956@2x`, `179x32`) must remain bit-for-bit identical.
            let tradResult = LockScreenIslandMetrics.resolveValidatedFromInputs(
                screenFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
                backingScaleFactor: 2.0,
                safeAreaTop: 32.0,
                auxLeft: CGRect(x: 0, y: 924, width: 645.5, height: 32),
                auxRight: CGRect(x: 824.5, y: 924, width: 645.5, height: 32)
            )
            let tradExact: Bool = {
                guard case .success(let resolved) = tradResult else { return false }
                return resolved.metrics == .referenceNotchedMacBook
            }()

            // 2. M5 Pro 16" PROLED XDR detached Dynamic Island ("Center HUD") resolves on frame 1!
            let proledFrame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
            let hudDefault = CGRect(x: 822, y: 1085, width: 84, height: 24) // 8 pt gap below top bezel (1117 - 1109)
            let hudHardware = CGRect(x: 846, y: 1088, width: 36, height: 18)
            let proledResult = LockScreenIslandMetrics.resolveValidatedFromInputs(
                screenFrame: proledFrame,
                backingScaleFactor: 2.0,
                safeAreaTop: 38.0,
                auxLeft: CGRect(x: 0, y: 1079, width: 846, height: 38),
                auxRight: CGRect(x: 882, y: 1079, width: 846, height: 38),
                centerHUD: LockScreenIslandMetrics.CenterHUDDisplayFrames(
                    defaultFrame: hudDefault,
                    minimalFrame: hudHardware,
                    hardwareFrame: hudHardware
                )
            )
            let proledResolvedOK: Bool = {
                guard case .success(let resolved) = proledResult else { return false }
                let m = resolved.metrics
                return m.anchorMode == .floatingTopPill
                    && abs(m.topEdgeInset - 8.0) < 0.01
                    && m.centerCutoutWidth >= 84.0
                    && abs(m.expandedBodyWidth - (m.centerCutoutWidth + 74.0)) < 0.01
                    && abs(m.panelWindowFrame.midX - hudDefault.midX) <= 0.5
                    && m.notchHeight >= 38.0
                    && resolved.cacheUpdate != nil
            }()

            // 3. Top-attached compact cutout (`36 pt < 60 pt`, previously rejected by `< 60.0` floor) now succeeds on frame 1!
            let compactResult = LockScreenIslandMetrics.resolveValidatedFromInputs(
                screenFrame: proledFrame,
                backingScaleFactor: 2.0,
                safeAreaTop: 38.0,
                auxLeft: CGRect(x: 0, y: 1079, width: 846, height: 38),
                auxRight: CGRect(x: 882, y: 1079, width: 846, height: 38)
            )
            let compactCutoutOK: Bool = {
                guard case .success(let resolved) = compactResult else { return false }
                return resolved.metrics.anchorMode == .physicalNotch
                    && abs(resolved.metrics.centerCutoutWidth - 36.0) < 0.01
                    && abs(resolved.metrics.expandedBodyWidth - 110.0) < 0.01
                    && abs(resolved.metrics.notchHeight - 38.0) < 0.01
            }()

            // 4. `safeAreaTop > 0` with missing auxiliary rects defers initially with `geometry_missing_auxiliary_areas`,
            //    then resolves cleanly to floating top pill when wait budget expires (`allowFallbackAfterWait == true`).
            let missingAuxFirst = LockScreenIslandMetrics.resolveValidatedFromInputs(
                screenFrame: proledFrame,
                backingScaleFactor: 2.0,
                safeAreaTop: 38.0,
                auxLeft: nil,
                auxRight: nil,
                allowFallbackAfterWait: false
            )
            let missingAuxCodeOK: Bool = {
                guard case .failure(let err) = missingAuxFirst else { return false }
                return err.category == .geometry && err.code == .geometryMissingAuxiliaryAreas
            }()
            let missingAuxFallback = LockScreenIslandMetrics.resolveValidatedFromInputs(
                screenFrame: proledFrame,
                backingScaleFactor: 2.0,
                safeAreaTop: 38.0,
                auxLeft: nil,
                auxRight: nil,
                allowFallbackAfterWait: true
            )
            let missingAuxFallbackOK: Bool = {
                guard case .success(let resolved) = missingAuxFallback else { return false }
                return resolved.metrics.anchorMode == .floatingTopPill && resolved.metrics.notchHeight >= 38.0
            }()

            // 5. External non-notch display unchanged + explicit geometry error codes for invalid bounds / out-of-range / transient timeout.
            let externalResult = LockScreenIslandMetrics.resolveValidatedFromInputs(
                screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                backingScaleFactor: 2.0,
                safeAreaTop: 0.0,
                auxLeft: nil,
                auxRight: nil
            )
            let externalExact: Bool = {
                guard case .success(let resolved) = externalResult else { return false }
                return resolved.metrics == .referenceExternalDisplay
            }()

            let invalidBoundsErr: Bool = {
                let res = LockScreenIslandMetrics.resolveValidatedFromInputs(
                    screenFrame: .zero, backingScaleFactor: 2.0, safeAreaTop: 0, auxLeft: nil, auxRight: nil
                )
                guard case .failure(let e) = res else { return false }
                return e.category == .geometry && e.code == .geometryInvalidScreenBounds
            }()
            let outOfRangeErr: Bool = {
                let res = LockScreenIslandMetrics.resolveValidatedFromInputs(
                    screenFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    backingScaleFactor: 2.0,
                    safeAreaTop: 32.0,
                    auxLeft: CGRect(x: 0, y: 768, width: 100, height: 32),
                    auxRight: CGRect(x: 700, y: 768, width: 300, height: 32)
                )
                guard case .failure(let e) = res else { return false }
                return e.category == .geometry && e.code == .geometryCutoutWidthOutOfRange
            }()
            let transientTimeoutErr: Bool = {
                let res = LockScreenIslandMetrics.resolveValidatedFromInputs(
                    screenFrame: proledFrame,
                    backingScaleFactor: 2.0,
                    safeAreaTop: 0.0,
                    auxLeft: nil,
                    auxRight: nil,
                    isKnownNotchedDisplay: true,
                    cachedNotch: nil,
                    allowFallbackAfterWait: true
                )
                guard case .failure(let e) = res else { return false }
                return e.category == .geometry && e.code == .geometryTransientSafeAreaTimeout
            }()

            // 6. Verify all 3 `island_presentation_failed` categories (`geometry`, `cgs_space`, `panel`)
            //    propagate into `agent-events.jsonl`, `agent-status.json` (`lastIslandPresentationError`),
            //    and `RecognizeMeDiagnosticExporter` (`diagnostics-summary.json`).
            let logURL21 = issue21Dir.appendingPathComponent("agent-events.jsonl")
            let statusURL21 = issue21Dir.appendingPathComponent("agent-status.json")
            let zipURL21 = issue21Dir.appendingPathComponent("issue21-diag.zip")
            let kc21 = InMemoryKeychainBackend()
            let vault21 = TemplateVault(
                vaultDirectoryURL: issue21Dir.appendingPathComponent("Vault", isDirectory: true),
                keychainService: "ryo.RecognizeMe.test.issue21.template",
                keyStore: KeychainEnrollmentKeyStore(backend: kc21)
            )
            let escrow21 = EscrowSecretVault(
                service: "ryo.RecognizeMe.test.issue21.escrow",
                account: "escrow.v1",
                keychainBackend: kc21
            )
            let adj21 = UnlockAdjudicator(
                templateVault: vault21,
                escrowVault: escrow21,
                calibrator: calibrator,
                lockoutStore: KeychainLockoutStateStore(backend: kc21)
            )
            let isLocked21 = Mutex<Bool>(false)
            let mon21 = LockScreenSessionMonitor(
                deferInitialQuery: true,
                sessionLockedProvider: { isLocked21.withLock { $0 } },
                lockUIShowingProvider: { isLocked21.withLock { $0 } },
                screenSaverRunningProvider: { false }
            )
            let agent21 = LockScreenUnlockAgent(
                configuration: LockScreenUnlockAgentConfiguration(
                    attachToCGSSpace: false,
                    startIslandController: true,
                    publishSystemStatusSnapshots: false,
                    muteAudio: true,
                    eventLogURL: logURL21
                ),
                initialSettings: RecognizeMeSettings(reauthTimeoutSeconds: 0.0),
                pipelineRuntime: RecognitionPipelineRuntime(adjudicator: adj21),
                externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: kc21),
                sessionMonitor: mon21,
                legacyKeychainMigrationHandler: { .alreadyCompleted }
            )
            agent21.start()
            await agent21.waitForStartupReady()

            let injectedCases: [IslandPresentationFailure] = [
                IslandPresentationFailure(category: .geometry, code: .geometryMissingAuxiliaryAreas, detail: "safeTop=38.0"),
                IslandPresentationFailure(category: .cgsSpace, code: .cgsSpaceCreateFailed, detail: "level=401"),
                IslandPresentationFailure(category: .panel, code: .panelNotVisibleAfterShow, detail: "primaryVisible=false"),
            ]
            var observedStatusErrors: [String] = []
            for failure in injectedCases {
                agent21.islandController.presentationFailureOverrideForTesting = failure
                isLocked21.withLock { $0 = true }
                mon21.recalibrateNow()
                let deadline = Date().addingTimeInterval(2.0)
                while agent21.lastIslandPresentationError != failure.logSummary && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(25))
                }
                if let errStr = agent21.lastIslandPresentationError {
                    observedStatusErrors.append(errStr)
                }
                isLocked21.withLock { $0 = false }
                mon21.recalibrateNow()
                try? await Task.sleep(for: .milliseconds(40))
            }
            agent21.islandController.presentationFailureOverrideForTesting = nil
            agent21.stop()

            RecognizeMeJSONLLogger.flush()
            let eventsText21 = (try? String(contentsOf: logURL21, encoding: .utf8)) ?? ""
            let failedEvents21 = eventsText21.split(separator: "\n").compactMap { line in
                try? JSONDecoder().decode(AgentTelemetryEvent.self, from: Data(line.utf8))
            }.filter { $0.event == "island_presentation_failed" }
            let loggedAll3Categories = failedEvents21.contains { $0.detail.contains("category=geometry code=geometry_missing_auxiliary_areas") }
                && failedEvents21.contains { $0.detail.contains("category=cgs_space code=cgs_space_create_failed") }
                && failedEvents21.contains { $0.detail.contains("category=panel code=panel_not_visible_after_show") }
            let statusTrackedAll3 = observedStatusErrors.count == 3
                && observedStatusErrors[0].contains("category=geometry code=geometry_missing_auxiliary_areas")
                && observedStatusErrors[1].contains("category=cgs_space code=cgs_space_create_failed")
                && observedStatusErrors[2].contains("category=panel code=panel_not_visible_after_show")

            // Persist a status snapshot with `lastIslandPresentationError` and verify DiagnosticLogExporter preserves it + new display fields.
            let exportStatusSnap = RecognizeMeAgentStatusSnapshot(
                isAgentRunning: true,
                readinessState: "ready",
                lastIslandPresentationError: observedStatusErrors.last
            )
            let snapEncoder = JSONEncoder()
            snapEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try RecognizeMeSecureFileIO.writePrivateAtomic(snapEncoder.encode(exportStatusSnap), to: statusURL21)
            let displayFixture = DiagnosticDisplayInfo(
                localizedName: "Built-in PROLED XDR",
                isBuiltIn: true,
                hasPhysicalNotch: true,
                width: 1728,
                height: 1117,
                backingScaleFactor: 2.0,
                isMain: true,
                safeAreaTop: 38.0,
                auxiliaryCutoutWidth: 36.0,
                centerHUDDefaultWidth: 84.0,
                centerHUDDefaultHeight: 24.0,
                centerHUDHardwareWidth: 36.0,
                resolvedAnchorMode: "floatingTopPill",
                geometryFailureCode: nil
            )
            let exportRes21 = try RecognizeMeDiagnosticExporter.exportArchive(
                options: DiagnosticExportOptions(
                    appSupportDirectory: issue21Dir,
                    destinationZipURL: zipURL21,
                    includeOSLog: false,
                    includeHardwareProbes: false,
                    displaysSnapshot: [displayFixture]
                )
            )
            // Extract `diagnostics-summary.json` from the archive and confirm both `lastIslandPresentationError` and display fields round-trip.
            let unzipDir21 = issue21Dir.appendingPathComponent("unzipped", isDirectory: true)
            let dittoProc = Process()
            dittoProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            dittoProc.arguments = ["-x", "-k", exportRes21.exportedPath, unzipDir21.path]
            try dittoProc.run()
            dittoProc.waitUntilExit()
            let summaryURL21 = unzipDir21
                .appendingPathComponent("issue21-diag", isDirectory: true)
                .appendingPathComponent("diagnostics-summary.json")
            let decodedSummary21 = try? JSONDecoder().decode(
                DiagnosticEnvironmentSummary.self,
                from: Data(contentsOf: summaryURL21)
            )
            let exportRoundTripOK = (decodedSummary21?.agentStatus?.lastIslandPresentationError == observedStatusErrors.last
                && decodedSummary21?.displays.first?.safeAreaTop == 38.0
                && decodedSummary21?.displays.first?.centerHUDDefaultWidth == 84.0
                && decodedSummary21?.displays.first?.resolvedAnchorMode == "floatingTopPill")

            // 7. Repeated CGS space prepare/teardown cycles must leave ZERO leaked level-401 spaces.
            let ledger21 = issue21Dir.appendingPathComponent("space-ledger.json")
            let bridge21 = SkyLightSpaceBridge.shared
            let level401Before = Set(bridge21.enumerateAllSpaces().filter { $0.type == 3 && $0.absoluteLevel == 401 }.map(\.spaceID))
            let spaceMgr21 = LockScreenSpaceManager(
                absoluteLevel: LockScreenSpaceManager.defaultAbsoluteLevel,
                ownerTag: "ryo.RecognizeMe.test.issue21.\(UUID().uuidString)",
                ledgerURL: ledger21
            )
            var createdIDs: [UInt64] = []
            for _ in 0..<4 {
                let audit = spaceMgr21.prepareSpace()
                if let sid = audit.activeSpaceID {
                    createdIDs.append(sid)
                }
                _ = spaceMgr21.teardown()
            }
            let level401After = Set(bridge21.enumerateAllSpaces().filter { $0.type == 3 && $0.absoluteLevel == 401 }.map(\.spaceID))
            let zeroLeakedSpaces = (createdIDs.count == 4 && level401After.subtracting(level401Before).isEmpty && spaceMgr21.activeSpaceID == nil)

            check(
                "T40 Issue #21 Island Failure Reason Split, PROLED XDR / Compact Cutout Geometry, Diagnostics Export & Zero CGS Space Leak",
                tradExact
                    && proledResolvedOK
                    && compactCutoutOK
                    && missingAuxCodeOK
                    && missingAuxFallbackOK
                    && externalExact
                    && invalidBoundsErr
                    && outOfRangeErr
                    && transientTimeoutErr
                    && loggedAll3Categories
                    && statusTrackedAll3
                    && exportRoundTripOK
                    && zeroLeakedSpaces,
                "trad=\(tradExact) proled=\(proledResolvedOK) compact=\(compactCutoutOK) missingAux=\(missingAuxCodeOK)/\(missingAuxFallbackOK) ext=\(externalExact) errs=(\(invalidBoundsErr),\(outOfRangeErr),\(transientTimeoutErr)) logs=\(loggedAll3Categories) status=\(statusTrackedAll3) export=\(exportRoundTripOK) zeroLeak=\(zeroLeakedSpaces)(created=\(createdIDs.count))"
            )
        } catch {
            check("T40 Issue #21 fixture", false, String(describing: error))
        }
    }
}

@main
struct VerifyUnlockGateMain {
    static func main() async {
        if CommandLine.arguments.dropFirst().first == "--benchmark" {
            guard CommandLine.arguments.count == 3 else {
                fputs("Usage: --benchmark <Release RecognizeMe.app>\n", stderr)
                exit(2)
            }
            do {
                try await benchmarkPipeline(appURL: URL(fileURLWithPath: CommandLine.arguments[2]))
            } catch {
                fputs("Benchmark failed: \(error)\n", stderr)
                exit(1)
            }
            return
        }
        var runner = UnlockGateVerificationRunner()
        let code = await runner.runAll()
        exit(code)
    }
}
