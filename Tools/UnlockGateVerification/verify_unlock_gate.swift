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

import CoreGraphics
import CoreML
import CryptoKit
import Foundation
import ImageIO
import QuartzCore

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
    func clearEscrowedSecret() async {}
    func registerEnrolledTemplate(
        userID: UUID,
        samples: [EnrollmentFeatureSample],
        providerID: String,
        usedFewerAngles: Bool,
        faceRole: EnrolledFaceRole
    ) async throws -> UUID { userID }
    func removeEnrolledTemplate(userID: UUID) async {}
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
    func resetLockoutAfterPasscodeAuth() async {}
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

    func isAccessibilityTrusted() -> Bool { trusted }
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
            let testVault = EscrowSecretVault(
                service: "ryo.RecognizeMe.test.unlockGate.\(UUID().uuidString)",
                account: "ephemeral.test.escrow"
            )
            let secretString = "P@ssw0rd!9"
            try? testVault.storeSecret(Data(secretString.utf8), label: "RecognizeMe Ephemeral Test")
            defer { testVault.clearSecret() }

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
                account: "escrow"
            )
            try? eVault.storeSecret(Data("secret".utf8), label: "Test")
            defer { eVault.clearSecret() }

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
                persistLockoutState: false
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
                init(_ start: Date) { self.current = start }
                func now() -> Date { lock.withLock { current } }
                func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
                func set(_ date: Date) { lock.withLock { current = date } }
            }

            nonisolated final class InMemoryLockoutStore: LockoutStateStoring, @unchecked Sendable {
                private let lock = NSLock()
                private var stored: PersistedLockoutState?
                init(initial: PersistedLockoutState? = nil) { self.stored = initial }
                func load() -> PersistedLockoutState? { lock.withLock { stored } }
                func save(_ state: PersistedLockoutState) { lock.withLock { stored = state } }
                func clear() { lock.withLock { stored = nil } }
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
                loginSessionTokenProvider: { "boot:BOOT-1|audit:500" }
            )
            let stateWithoutAuthRecord = await adjRun1.syncState()
            let remainingWithoutAuthRecord = await adjRun1.reauthWindowRemainingSeconds()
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
                loginSessionTokenProvider: { "boot:BOOT-2|audit:501" }
            )
            let stateWithMissingTimestamp = await adjLegacy.syncState()

            check(
                "T19 Persistence (Missing Auth Record Blocks Unlock, New Login Session Resets, Legacy Decode)",
                stateWithoutAuthRecord == .lockedOut(reason: .reauthTimeout)
                    && remainingWithoutAuthRecord == 0.0
                    && stateWithMissingTimestamp == .lockedOut(reason: .reauthTimeout)
                    && stateSameSessionRestart == .lockedOut(reason: .reauthTimeout)
                    && stateNewLoginSession == .ready(enrolledUserCount: 1)
                    && remNewLoginSession == 2700.0
                    && decodedLegacyLockout?.consecutiveFailures == 2
                    && decodedLegacyLockout?.lockoutReason == .consecutiveFailures
                    && decodedLegacyLockout?.lastManualAuthAtEpochSeconds == nil
                    && decodedLegacyLockout?.loginSessionToken == nil,
                "missingRecord=\(stateWithoutAuthRecord) missingTimestamp=\(stateWithMissingTimestamp) sameSession=\(stateSameSessionRestart) newBoot=\(stateNewLoginSession) remNew=\(String(describing: remNewLoginSession))"
            )
        }

        print("=== Summary: \(passCount) passed, \(failures.count) failed ===")
        return failures.isEmpty ? 0 : 1
    }
}

@main
struct VerifyUnlockGateMain {
    static func main() async {
        var runner = UnlockGateVerificationRunner()
        let code = await runner.runAll()
        exit(code)
    }
}
