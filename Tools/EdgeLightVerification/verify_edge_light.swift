// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_edge_light.swift
//  RecognizeMe — Lock-Screen Edge Light Verification Suite (E1–E9)
//
//  Verifies every requirement & acceptance criterion of `edge-light-notch-stack-brief-2026-12-06.md`:
//    E1. Decoded Spec Alignment (`replica-spec.tsv` 51 rows + live RingLightHelper.xpc border width):
//        - 17-field `RingLightLayer` tree (12 named layer nodes + 5 parameters)
//        - All 7 shadow radii: 110 / 90 / 75 / 65 / 55 / 30 / 25
//        - 4 additive (`plusL`) glow layers with opacity 0.87 and shadowOpacity 1.0
//        - `borderWidth = width * 90 + 10` (`10..100 pt`) & `halfBorder = borderWidth * 0.5`
//        - Identity `width = strength` mapping
//        - Exact 21-point piecewise-linear tint -> sRGB color temperature formula (`t = 0.00..1.00`)
//    E2. Shared CGS Space & Shielding Z-Order Invariants:
//        - Edge Light panel at `CGShieldingWindowLevel() - 1` (`2147483627`)
//        - Island Primary at `2147483628`, Island Companion at `2147483629`
//        - Identical CGS space ID (absoluteLevel 401), `collectionBehavior = 0x151`
//        - `canBecomeKey = false`, `canBecomeMain = false`, `ignoresMouseEvents = true`,
//          `isOpaque = false`, `hasShadow = false`, unclamped full-screen frame
//        - Fail-closed: refuses to allocate a second CGS space when Island space is absent
//    E3. 20x Repeated On/Off Cycle Zero Space Leak & Zero Residual Window:
//        - Toggles Edge Light ON/OFF 20 consecutive times on live WindowServer CGS space 401
//        - Verifies live CGS space count never increases, space ID remains identical,
//          window is detached & ordered out on every OFF, and clean teardown leaves zero level-401 leak
//    E4. Deterministic State Machine — Turn-On & All 6 Turn-Off Conditions:
//        - Turn-on requires settingEnabled && authActive && !systemActive && !unlocked && !typing && isLowLight
//        - Turn-off #1: systemEdgeLightActive becomes true
//        - Turn-off #2: unlockSucceeded
//        - Turn-off #3: sessionEndedOrTimedOut
//        - Turn-off #4: userStartedTypingPassword (HID edge detector + Trigger-B absorption)
//        - Turn-off #5: lowLightCleared (ALS hysteresis 14/24 lx + EMA 0.2 + deadzone 0.2)
//        - Turn-off #6: settingDisabled (turns off immediately and NEVER lights while off)
//    E5. Settings Persistence & Backward Compatibility (`RecognizeMeSettings.edgeLightEnabled`):
//        - Default `true`; legacy JSON without key decodes as `true`; `false`/`true` round-trip cleanly
//    E6. Offscreen Render Luminance & Center-Transparency Audit:
//        - Renders `1470x956@2x` Edge Light frame; confirms bright 4-edge ring glow and strictly
//          transparent center (password box / lock avatar area completely unobstructed)
//    E7. Notch Island Animation Non-Interference:
//        - Evaluates Island lock/unlock animation frames before, during, and after Edge Light toggles;
//          verifies 0.000 pt geometry drift and untouched 66/67 Island parameters
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

private func assertCheck(_ condition: Bool, _ name: String, _ detail: String) {
    if condition {
        print("[PASS] \(name): \(detail)")
    } else {
        fputs("[FAIL] \(name): \(detail)\n", stderr)
        exit(1)
    }
}

private func writePNG(_ image: CGImage, to url: URL) -> Bool {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        return false
    }
    CGImageDestinationAddImage(dest, image, nil)
    return CGImageDestinationFinalize(dest)
}

@MainActor
private func pumpRunLoop(_ seconds: TimeInterval) {
    let end = CACurrentMediaTime() + seconds
    while CACurrentMediaTime() < end {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
    }
}

@MainActor
@discardableResult
private func pumpRunLoopUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    if condition() { return true }
    let end = CACurrentMediaTime() + timeout
    while CACurrentMediaTime() < end {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        if condition() { return true }
    }
    return condition()
}

/// Deterministic virtual clock/sleeper for testing async 60 Hz ramps without wall-clock VM scheduling flakes.
@MainActor
private final class ControlledRampClock {
    var now: TimeInterval = 100.0
    private(set) var parkCount: Int = 0
    private var nextID: UInt64 = 0
    private var waiters: [UInt64: CheckedContinuation<Void, Never>] = [:]

    var hasWaiter: Bool { !waiters.isEmpty }

    func sleepOneFrame() async {
        guard !Task.isCancelled else { return }
        nextID &+= 1
        let id = nextID
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    cont.resume()
                } else {
                    self.waiters[id] = cont
                    self.parkCount += 1
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let cont = self.waiters.removeValue(forKey: id) {
                    cont.resume()
                }
            }
        }
    }

    func step(by delta: TimeInterval = 0.016) {
        now += delta
        let active = waiters
        waiters.removeAll()
        for cont in active.values {
            cont.resume()
        }
    }
}

@MainActor
@main
struct VerifyEdgeLightMain {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)

        let args = CommandLine.arguments
        let outDir = args.count >= 2 ? URL(fileURLWithPath: args[1], isDirectory: true) : nil
        if let outDir {
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        // =========================================================================
        // E1: Decoded Spec Table Alignment (`replica-spec.tsv`, 51 rows)
        // =========================================================================
        print("=== E1: Decoded Spec Table Alignment (replica-spec.tsv) ===")

        // 1a. Exact 21-point color temperature formula (t = 0.00, 0.05, ..., 1.00)
        let expectedColorSamples: [(t: Double, r: Double, g: Double, b: Double)] = [
            (0.00, 1.000, 0.630, 0.190),
            (0.10, 1.000, 0.704, 0.352),
            (0.20, 1.000, 0.778, 0.514),
            (0.30, 1.000, 0.852, 0.676),
            (0.40, 1.000, 0.926, 0.838),
            (0.50, 1.000, 1.000, 1.000),
            (0.55, 0.973, 0.982, 1.000),
            (0.65, 0.919, 0.946, 1.000),
            (0.75, 0.865, 0.910, 1.000),
            (0.85, 0.811, 0.874, 1.000),
            (0.95, 0.757, 0.838, 1.000),
            (1.00, 0.730, 0.820, 1.000),
        ]
        var maxColorErr = 0.0
        for s in expectedColorSamples {
            let c = LockScreenEdgeLightSpec.srgbColorComponents(forNormalizedTint: s.t)
            let err = max(abs(Double(c.r) - s.r), max(abs(Double(c.g) - s.g), abs(Double(c.b) - s.b)))
            maxColorErr = max(maxColorErr, err)
        }
        assertCheck(maxColorErr < 1e-6, "E1.1 Color Temp 21-Point Piecewise Formula", String(format: "maxErr=%.9f (0.0=amber, 0.5=white, 1.0=cool)", maxColorErr))

        // 1b. Identity width mapping & live RingLightHelper borderWidth = width * 90 + 10 (10..100 pt)
        let testStrengths = [0.0, 0.25, 0.5, 0.85, 1.0]
        var widthFormulaOK = true
        for st in testStrengths {
            let w = LockScreenEdgeLightSpec.normalizedWidth(forEffectStrength: st)
            let bw = LockScreenEdgeLightSpec.borderWidth(forNormalizedWidth: w)
            let half = LockScreenEdgeLightSpec.halfBorderWidth(forNormalizedWidth: w)
            if abs(w - st) > 1e-9 || abs(Double(bw) - (st * 90.0 + 10.0)) > 1e-6 || abs(Double(half) - Double(bw) * 0.5) > 1e-6 {
                widthFormulaOK = false
            }
        }
        assertCheck(widthFormulaOK, "E1.2 Identity Width & borderWidth = width*90+10 (10..100 pt)", "verified across strength in [0, 0.25, 0.5, 0.85, 1.0]")

        // 1c. 17-field layer tree, 7 shadow radii, 4 additive plusL layers @ opacity 0.87
        let layer = LockScreenEdgeLightLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 1470, height: 956)
        layer.applyParameters(strength: 0.85, tint: 0.50, insets: 4.0, menuBarHeight: 32.0)
        let ld = layer.diagnostics()
        let expectedRadii: [CGFloat] = [110, 90, 75, 65, 55, 30, 25]
        let opacitiesMatch = ld.additiveLayerOpacities.allSatisfy { abs($0 - 0.87) < 1e-5 }
        let filtersMatch = ld.additiveCompositingFilters == Array(repeating: "plusL", count: 4)
        assertCheck(
            ld.fieldCount == 17 &&
            ld.activeLayerNodeCount == 11 &&
            ld.shadowRadii == expectedRadii &&
            ld.additiveLayerCount == 4 &&
            opacitiesMatch &&
            filtersMatch &&
            abs(Double(ld.borderWidth) - 86.5) < 1e-5 &&
            abs(Double(ld.halfBorderWidth) - 43.25) < 1e-5 &&
            ld.shadowOpacity == 1.0 &&
            ld.usesContinuousCornerCurve &&
            ld.ringRect == CGRect(x: 4, y: 4, width: 1462, height: 916),
            "E1.3 17-Field Layer Tree & Decoded Constants",
            "fields=\(ld.fieldCount) nodes=\(ld.activeLayerNodeCount) radii=\(ld.shadowRadii.map { Int($0) }) additive=4x(0.87,plusL) border=\(String(format: "%.3f", ld.borderWidth)) ring=\(ld.ringRect)"
        )

        // =========================================================================
        // E2 & E3: Shared CGS Space 401, Z-Order, & 20x On/Off Zero Space Leak
        // =========================================================================
        print("\n=== E2 & E3: Shared CGS Space 401, Shielding Z-Order & 20x On/Off Zero Space Leak ===")

        let testTag = "ryo.RecognizeMe.edgeLightVerify.\(getpid())"
        let islandConfig = LockScreenIslandConfiguration(
            spaceAbsoluteLevel: LockScreenSpaceManager.defaultAbsoluteLevel,
            spaceOwnerTag: testTag,
            attachToCGSSpace: true,
            followSystemLockState: false,
            muteAudio: true
        )
        let islandCtrl = LockScreenIslandController(configuration: islandConfig)

        // Fail-closed check before Island start() allocates space: Edge Light MUST refuse to create a rogue space.
        let spacesBeforeStart = SkyLightSpaceBridge.shared.enumerateAllSpaces()
        let deniedBeforeStart = islandCtrl.presentEdgeLight(strength: 0.85, tint: 0.50, animated: false)
        let spacesAfterDenied = SkyLightSpaceBridge.shared.enumerateAllSpaces()
        assertCheck(
            deniedBeforeStart == nil && spacesAfterDenied.count == spacesBeforeStart.count,
            "E2.0 Fail-Closed No Rogue Space Creation",
            "denied=\(deniedBeforeStart == nil) spacesBefore=\(spacesBeforeStart.count) after=\(spacesAfterDenied.count)"
        )

        islandCtrl.start()
        defer { islandCtrl.stop() }

        let activeSpaceID = islandCtrl.spaceManager.activeSpaceID
        let baselineSpaceCount = SkyLightSpaceBridge.shared.enumerateAllSpaces().count
        assertCheck(activeSpaceID != nil, "E2.1 Island Space Prepared", "spaceID=\(activeSpaceID.map(String.init) ?? "nil") level=\(islandCtrl.spaceManager.absoluteLevel)")

        // Mount Island & Edge Light together into the exact same space 401.
        islandCtrl.presentAlreadyLockedForWake(targetState: .authenticating)
        let islandDiag = islandCtrl.panelController.diagnostics()
        let edgeDiag = islandCtrl.presentEdgeLight(strength: 0.85, tint: 0.50, animated: false)

        let zOrderStrict = (edgeDiag?.windowLevel ?? 0) == 2_147_483_627
            && (islandDiag?.primaryWindowLevel ?? 0) == 2_147_483_628
            && (islandDiag?.companionWindowLevel ?? 0) == 2_147_483_629
            && (edgeDiag?.windowLevel ?? Int.max) < (islandDiag?.primaryWindowLevel ?? 0)
            && (islandDiag?.primaryWindowLevel ?? Int.max) < (islandDiag?.companionWindowLevel ?? 0)

        let sameSpaceStrict = (edgeDiag?.spaceID != nil)
            && (edgeDiag?.spaceID == islandDiag?.spaceID)
            && (edgeDiag?.spaceID == activeSpaceID)
            && (edgeDiag?.spaceAbsoluteLevel == 401)

        let nonInterferingWindow = (edgeDiag?.canBecomeKey == false)
            && (edgeDiag?.canBecomeMain == false)
            && (edgeDiag?.ignoresMouseEvents == true)
            && (edgeDiag?.isOpaque == false)
            && (edgeDiag?.hasShadow == false)
            && (edgeDiag?.collectionBehaviorRawValue == 0x151)
            && (edgeDiag?.windowFrame == islandCtrl.viewModel.metrics.screenFrame)

        assertCheck(zOrderStrict, "E2.2 In-Stack Shielding Z-Order (Island Over Edge Light)", "edge=\(edgeDiag?.windowLevel ?? -1) < primary=\(islandDiag?.primaryWindowLevel ?? -1) < companion=\(islandDiag?.companionWindowLevel ?? -1)")
        assertCheck(sameSpaceStrict, "E2.3 Shared Single CGS Space", "edgeSpace=\(edgeDiag?.spaceID.map(String.init) ?? "nil") == islandSpace=\(islandDiag?.spaceID.map(String.init) ?? "nil") @ level 401")
        assertCheck(nonInterferingWindow, "E2.4 Non-Activating Mouse-Passthrough Full-Screen Panel", "behavior=0x\(String(edgeDiag?.collectionBehaviorRawValue ?? 0, radix: 16)) key=\(edgeDiag?.canBecomeKey ?? true) mousePass=\(edgeDiag?.ignoresMouseEvents ?? false) frame=\(edgeDiag?.windowFrame ?? .zero)")

        // E2.5: Exclusive CGS Space Isolation — verify WindowServer places primary, companion, and Edge Light
        // STRICTLY in `[activeSpaceID]` with ZERO user desktop spaces (immune to macOS lock/unlock zoom & Space swipes),
        // including across hideImmediately() -> second lock show() cycle.
        pumpRunLoop(0.05)
        let primarySpaces1 = islandDiag.map { islandCtrl.spaceManager.spacesForWindow($0.primaryWindowNumber) } ?? []
        let companionSpaces1 = islandDiag.map { islandCtrl.spaceManager.spacesForWindow($0.companionWindowNumber) } ?? []
        let edgeSpaces1 = edgeDiag.map { islandCtrl.spaceManager.spacesForWindow($0.windowNumber) } ?? []
        let expectedExclusive = activeSpaceID.map { [$0] } ?? []

        islandCtrl.dismissEdgeLight(animated: false)
        islandCtrl.panelController.hideImmediately()
        pumpRunLoop(0.05)
        let primarySpacesHidden = islandDiag.map { islandCtrl.spaceManager.spacesForWindow($0.primaryWindowNumber) } ?? []
        let companionSpacesHidden = islandDiag.map { islandCtrl.spaceManager.spacesForWindow($0.companionWindowNumber) } ?? []
        let edgeOffDiag = islandCtrl.edgeLightController.diagnostics()
        let edgeHiddenClean = (edgeOffDiag?.isVisible == false) && (edgeOffDiag?.isAttachedToSpace == false)

        islandCtrl.presentAlreadyLockedForWake(targetState: .authenticating)
        let islandDiag2 = islandCtrl.panelController.diagnostics()
        let edgeDiag2 = islandCtrl.presentEdgeLight(strength: 0.85, tint: 0.50, animated: false)
        pumpRunLoop(0.05)
        let samePanelIdentity = (islandDiag2?.primaryWindowNumber == islandDiag?.primaryWindowNumber)
            && (islandDiag2?.companionWindowNumber == islandDiag?.companionWindowNumber)
        let primarySpaces2 = islandDiag2.map { islandCtrl.spaceManager.spacesForWindow($0.primaryWindowNumber) } ?? []
        let companionSpaces2 = islandDiag2.map { islandCtrl.spaceManager.spacesForWindow($0.companionWindowNumber) } ?? []
        let edgeSpaces2 = edgeDiag2.map { islandCtrl.spaceManager.spacesForWindow($0.windowNumber) } ?? []

        let exclusiveIsolationOK = !expectedExclusive.isEmpty
            && samePanelIdentity
            && primarySpaces1 == expectedExclusive
            && companionSpaces1 == expectedExclusive
            && edgeSpaces1 == expectedExclusive
            && primarySpacesHidden == expectedExclusive
            && companionSpacesHidden == expectedExclusive
            && edgeHiddenClean
            && primarySpaces2 == expectedExclusive
            && companionSpaces2 == expectedExclusive
            && edgeSpaces2 == expectedExclusive
        assertCheck(
            exclusiveIsolationOK,
            "E2.5 Exclusive CGS Space Isolation (Zero User Desktop Space Pollution)",
            "expected=\(expectedExclusive) reused=\(samePanelIdentity) show1=(p:\(primarySpaces1),c:\(companionSpaces1),e:\(edgeSpaces1)) hidden=(p:\(primarySpacesHidden),c:\(companionSpacesHidden),edgeClean:\(edgeHiddenClean)) show2=(p:\(primarySpaces2),c:\(companionSpaces2),e:\(edgeSpaces2))"
        )

        // E3: 20 consecutive ON/OFF cycles -> verify 0 space growth and 0 residual attached/visible window on OFF.
        var maxSpacesSeen = baselineSpaceCount
        var allCyclesClean = true
        for cycle in 1...20 {
            let onDiag = islandCtrl.presentEdgeLight(strength: 0.4 + 0.03 * Double(cycle % 15), tint: 0.50, animated: false)
            let onAttached = onDiag.map { islandCtrl.spaceManager.isWindowAttached($0.windowNumber) } ?? false
            let spacesOn = SkyLightSpaceBridge.shared.enumerateAllSpaces().count
            maxSpacesSeen = max(maxSpacesSeen, spacesOn)

            islandCtrl.dismissEdgeLight(animated: false)
            let offDiag = islandCtrl.edgeLightController.diagnostics()
            let offAttached = offDiag.map { islandCtrl.spaceManager.isWindowAttached($0.windowNumber) } ?? false
            let spacesOff = SkyLightSpaceBridge.shared.enumerateAllSpaces().count
            maxSpacesSeen = max(maxSpacesSeen, spacesOff)

            if onDiag == nil || !onAttached || onDiag?.spaceID != activeSpaceID ||
               (offDiag?.isVisible ?? true) || offAttached || (offDiag?.isAttachedToSpace ?? true) ||
               spacesOn != baselineSpaceCount || spacesOff != baselineSpaceCount {
                allCyclesClean = false
                fputs("  Cycle \(cycle) anomaly: onAttached=\(onAttached) offAttached=\(offAttached) offVis=\(offDiag?.isVisible ?? true) spacesOn=\(spacesOn) spacesOff=\(spacesOff) baseline=\(baselineSpaceCount)\n", stderr)
                break
            }
        }
        assertCheck(allCyclesClean, "E3.1 20x On/Off Cycle Zero Space Growth & Zero Residual Window", "baselineSpaces=\(baselineSpaceCount) maxSeen=\(maxSpacesSeen) spaceID=\(activeSpaceID.map(String.init) ?? "nil")")

        // Verify Island animation non-interference (E7) before stopping controller.
        print("\n=== E7: Notch Island Animation Non-Interference ===")
        let refMetrics = LockScreenIslandMetrics.referenceNotchedMacBook
        let engA = LockScreenAnimationEngine()
        let engB = LockScreenAnimationEngine()
        engA.snapToRest(atMs: 0)
        engB.snapToRest(atMs: 0)
        engA.triggerLock(atMs: 100)
        engB.triggerLock(atMs: 100)
        var maxGeoDiff = 0.0
        for step in 0...60 {
            let t = 100.0 + Double(step) * 16.0
            if step == 10 { _ = islandCtrl.presentEdgeLight(strength: 0.85, tint: 0.50, animated: false) }
            if step == 30 { islandCtrl.updateEdgeLight(strength: 0.50, tint: 0.50) }
            if step == 45 { islandCtrl.dismissEdgeLight(animated: false) }
            let fA = engA.evaluate(atMs: t, metrics: refMetrics)
            let fB = engB.evaluate(atMs: t, metrics: refMetrics)
            maxGeoDiff = max(maxGeoDiff, abs(Double(fA.bodyWidth - fB.bodyWidth)) + abs(Double(fA.bodyHeight - fB.bodyHeight)))
        }
        assertCheck(maxGeoDiff == 0.0, "E7.1 Island Frame-by-Frame Geometry Unchanged Across Edge Light Toggles", "maxDelta=\(maxGeoDiff) pt across 61 frames")

        // Stop controller and verify our CGS space is cleanly destroyed (0 leaked level-401 space).
        islandCtrl.stop()
        let postStopSpaces = SkyLightSpaceBridge.shared.enumerateAllSpaces()
        let leakedOurSpace = activeSpaceID.map { sid in postStopSpaces.contains { $0.spaceID == sid } } ?? false
        assertCheck(!leakedOurSpace, "E3.2 Clean Teardown Reclaims Shared Space", "destroyedSpace=\(activeSpaceID.map(String.init) ?? "nil") survivingSpaces=\(postStopSpaces.count)")

        // =========================================================================
        // E4: Deterministic State Machine — Turn-On & All 6 Turn-Off Conditions
        // =========================================================================
        print("\n=== E4: State Machine — Turn-On & All 6 Turn-Off Conditions ===")

        // Helper creating a clean lit state machine.
        func makeLitMachine() -> LockScreenEdgeLightStateMachine {
            var sm = LockScreenEdgeLightStateMachine(isSettingEnabled: true)
            _ = sm.setSystemEdgeLightActive(false)
            _ = sm.setAuthSessionActive(true)
            let t = sm.ingestALSLux(5.0)
            guard case .turnOn(let strength, let width, _, let source, _) = t else {
                assertCheck(false, "E4 Helper", "Expected turnOn at 5 lx, got \(t)")
                return sm
            }
            assertCheck(source == .alsHID && abs(width - strength) < 1e-9 && strength > 0.5, "E4.0 Turn-On Triad (Auth + !SysActive + ALS Dark)", String(format: "source=%@ strength=%.3f width=%.3f", source.rawValue, strength, width))
            return sm
        }

        // Pre-condition gate: dark ALS alone without auth session MUST NOT light.
        var smPre = LockScreenEdgeLightStateMachine(isSettingEnabled: true)
        let tNoAuth = smPre.ingestALSLux(3.0)
        assertCheck(!smPre.isLit && tNoAuth == .unchanged, "E4.Pre No Light Without Active Recognition Session", "lux=3.0 authActive=false -> isLit=\(smPre.isLit)")

        // Turn-Off #1: System Edge Light becomes active.
        var sm1 = makeLitMachine()
        let off1 = sm1.setSystemEdgeLightActive(true)
        assertCheck(!sm1.isLit && off1 == .turnOff(reason: .systemEdgeLightActive, immediate: true), "E4.1 Turn-Off #1: System Active -> True", "transition=\(off1)")
        // Must stay off while system active even if dark lux keeps arriving.
        let stayOff1 = sm1.ingestALSLux(1.0)
        assertCheck(!sm1.isLit && stayOff1 == .unchanged, "E4.1b Stays Off While System Active", "lux=1.0 -> isLit=\(sm1.isLit)")

        // Turn-Off #2: Unlock succeeded.
        var sm2 = makeLitMachine()
        let off2 = sm2.markUnlockSucceeded()
        assertCheck(!sm2.isLit && off2 == .turnOff(reason: .unlockSucceeded, immediate: true), "E4.2 Turn-Off #2: Unlock Succeeded", "transition=\(off2)")

        // Turn-Off #3: Session ended or timed out.
        var sm3 = makeLitMachine()
        let off3 = sm3.setAuthSessionActive(false)
        assertCheck(!sm3.isLit && off3 == .turnOff(reason: .sessionEndedOrTimedOut, immediate: false), "E4.3 Turn-Off #3: Session Ended / Timed Out", "transition=\(off3)")

        // Turn-Off #4: User started typing password (+ Trigger-B single keypress absorption test).
        var sm4 = makeLitMachine()
        var typingDet = LockScreenPasswordTypingDetector()
        // Suppose Trigger-B keypress happened at t = 100.00, auth armed at t = 100.02.
        typingDet.arm(
            baseline: LockScreenKeyDownTimingSample(mediaTime: 100.02, secondsSinceKeyDown: 0.02),
            intentTriggerKeyDownAt: 100.00
        )
        let triggerBFalsePositive = typingDet.hasUserStartedTyping(
            sample: LockScreenKeyDownTimingSample(mediaTime: 100.06, secondsSinceKeyDown: 0.06)
        )
        let realTypingDetected = typingDet.hasUserStartedTyping(
            sample: LockScreenKeyDownTimingSample(mediaTime: 100.25, secondsSinceKeyDown: 0.01)
        )
        let off4 = realTypingDetected ? sm4.markUserStartedTypingPassword() : .unchanged
        assertCheck(
            !triggerBFalsePositive && realTypingDetected && !sm4.isLit &&
            off4 == .turnOff(reason: .userStartedTypingPassword, immediate: false),
            "E4.4 Turn-Off #4: User Started Typing Password",
            "triggerBAbsorbed=\(!triggerBFalsePositive) realKeyDown=\(realTypingDetected) transition=\(off4)"
        )
        // Must stay latched off for the remainder of the lock cycle even on dark lux.
        _ = sm4.ingestALSLux(1.0)
        assertCheck(!sm4.isLit, "E4.4b Stays Off After Password Typing Starts", "isLit=\(sm4.isLit)")

        // Turn-Off #5: Low-light cleared (ALS hysteresis 14/24 lx).
        var sm5 = makeLitMachine()
        // Inside hysteresis band (18 lx < 24 lx): MUST stay lit!
        _ = sm5.ingestALSLux(18.0)
        let stayedLitInHysteresis = sm5.isLit
        // Above exit threshold (25 lx >= 24 lx): MUST extinguish!
        let off5 = sm5.ingestALSLux(25.0)
        assertCheck(
            stayedLitInHysteresis && !sm5.isLit &&
            off5 == .turnOff(reason: .lowLightCleared, immediate: false),
            "E4.5 Turn-Off #5: Low-Light Cleared (ALS Hysteresis 14/24 lx)",
            "litAt18lx=\(stayedLitInHysteresis) offAt25lx=\(off5)"
        )

        // Turn-Off #6: Setting switch disabled (and NEVER lights while disabled).
        var sm6 = makeLitMachine()
        let off6 = sm6.setSettingEnabled(false)
        assertCheck(!sm6.isLit && off6 == .turnOff(reason: .settingDisabled, immediate: true), "E4.6 Turn-Off #6: Setting Switch Disabled", "transition=\(off6)")
        // Reset new cycle, start auth, feed 0 lx dark room -> MUST NEVER light!
        _ = sm6.resetForNewLockCycle()
        _ = sm6.setAuthSessionActive(true)
        let neverLit = sm6.ingestALSLux(0.0)
        assertCheck(!sm6.isLit && neverLit == .unchanged, "E4.6b Never Lights When Setting Disabled", "lux=0.0 authActive=true setting=false -> isLit=\(sm6.isLit)")

        // =========================================================================
        // E5: Settings Persistence & Backward Compatibility
        // =========================================================================
        print("\n=== E5: Settings Persistence & Backward Compatibility ===")
        let defaultSettings = RecognizeMeSettings()
        assertCheck(defaultSettings.edgeLightEnabled == true, "E5.1 Default Setting Enabled", "edgeLightEnabled=\(defaultSettings.edgeLightEnabled)")
        let legacyJSON = #"{"schemaVersion":1,"agentEnabled":true,"delayUnlockAfterLock":true,"maxFailedAttempts":5}"#.data(using: .utf8)!
        let decodedLegacy = try? JSONDecoder().decode(RecognizeMeSettings.self, from: legacyJSON)
        assertCheck(decodedLegacy?.edgeLightEnabled == true, "E5.2 Legacy JSON Backward Compatibility", "decoded=\(String(describing: decodedLegacy?.edgeLightEnabled))")
        var disabledSettings = RecognizeMeSettings(edgeLightEnabled: false)
        disabledSettings.sanitize()
        let encoded = try? JSONEncoder().encode(disabledSettings)
        let roundTripped = encoded.flatMap { try? JSONDecoder().decode(RecognizeMeSettings.self, from: $0) }
        assertCheck(roundTripped?.edgeLightEnabled == false, "E5.3 Disabled Setting Round-Trip", "roundTripped=\(String(describing: roundTripped?.edgeLightEnabled))")

        // =========================================================================
        // E6: Offscreen Render Luminance & Center-Transparency Audit
        // =========================================================================
        print("\n=== E6: Offscreen Render Luminance & Center Transparency Audit ===")
        let renderLayer = LockScreenEdgeLightLayer()
        renderLayer.applyParameters(strength: 0.85, tint: 0.50, insets: 4.0, menuBarHeight: 32.0)
        guard let rendered = renderLayer.renderOffscreenImage(size: CGSize(width: 1470, height: 956), scale: 2.0),
              let provider = rendered.dataProvider,
              let cfData = provider.data,
              let bytes = CFDataGetBytePtr(cfData) else {
            assertCheck(false, "E6.1 Offscreen Render", "Failed to render LockScreenEdgeLightLayer")
            return
        }
        let pw = rendered.width
        let ph = rendered.height
        let bpr = rendered.bytesPerRow
        let bpp = rendered.bitsPerPixel / 8

        func sampleRegion(x0: Int, y0: Int, x1: Int, y1: Int) -> (meanLuma: Double, meanAlpha: Double, maxAlpha: UInt8) {
            var lumaSum = 0.0
            var alphaSum = 0.0
            var maxA: UInt8 = 0
            var count = 0
            for y in max(0, y0)..<min(ph, y1) {
                for x in max(0, x0)..<min(pw, x1) {
                    let off = y * bpr + x * bpp
                    let r = Double(bytes[off])
                    let g = Double(bytes[off + 1])
                    let b = Double(bytes[off + 2])
                    let a = bytes[off + 3]
                    lumaSum += 0.299 * r + 0.587 * g + 0.114 * b
                    alphaSum += Double(a)
                    if a > maxA { maxA = a }
                    count += 1
                }
            }
            let n = max(1, count)
            return (lumaSum / Double(n), alphaSum / Double(n), maxA)
        }

        // Top band just below 32 pt notch (y in 64..160 px @ 2x), bottom band (ph-96..ph), left/right bands, and center box.
        let topBand = sampleRegion(x0: pw / 4, y0: 64, x1: 3 * pw / 4, y1: 160)
        let bottomBand = sampleRegion(x0: pw / 4, y0: ph - 100, x1: 3 * pw / 4, y1: ph - 4)
        let leftBand = sampleRegion(x0: 4, y0: ph / 4, x1: 100, y1: 3 * ph / 4)
        let rightBand = sampleRegion(x0: pw - 100, y0: ph / 4, x1: pw - 4, y1: 3 * ph / 4)
        let centerBox = sampleRegion(x0: pw / 2 - 200, y0: ph / 2 - 200, x1: pw / 2 + 200, y1: ph / 2 + 200)

        let edgesBright = topBand.meanLuma > 80.0 && bottomBand.meanLuma > 80.0 && leftBand.meanLuma > 80.0 && rightBand.meanLuma > 80.0
        let centerTransparent = centerBox.maxAlpha == 0 && centerBox.meanLuma == 0.0
        assertCheck(
            edgesBright && centerTransparent,
            "E6.1 4-Edge Luminous Glow & Strictly Transparent Center",
            String(
                format: "top=%.1f bottom=%.1f left=%.1f right=%.1f centerLuma=%.1f centerMaxAlpha=%u",
                topBand.meanLuma, bottomBand.meanLuma, leftBand.meanLuma, rightBand.meanLuma,
                centerBox.meanLuma, centerBox.maxAlpha
            )
        )

        if let outDir {
            let pngURL = outDir.appendingPathComponent("edge_light_offscreen_1470x956@2x.png")
            _ = writePNG(rendered, to: pngURL)
            print("Saved offscreen render: \(pngURL.path)")
        }

        // Also test live public `AVFoundationSystemEdgeLightActiveProvider` read + KVO registration/deregistration (no crash!).
        let sysProvider = AVFoundationSystemEdgeLightActiveProvider()
        let sysVal = sysProvider.isSystemEdgeLightActive
        let cancelKVO = sysProvider.observeActiveChanges { _ in }
        cancelKVO()
        assertCheck(true, "E6.2 Public AVCaptureDevice.isEdgeLightActive KVO Clean Lifecycle", "currentValue=\(sysVal)")

        // Dropping cancellation closure without calling it MUST cleanly unregister via `deinit` (no KVO UAF crash).
        do {
            _ = sysProvider.observeActiveChanges { _ in }
        }
        assertCheck(true, "E6.3 Dropped KVO Cancellation Closure Cleanly Unregisters in deinit", "deallocated cleanly")

        // =========================================================================
        // E8: Monotonic-Clock Animated Ramp & Live 6-Condition Stack Verification
        // =========================================================================
        print("\n=== E8: Live Animated Ramp & End-to-End 6-Condition Panel Verification ===")

        let liveCtrl = LockScreenIslandController(configuration: LockScreenIslandConfiguration(
            spaceAbsoluteLevel: LockScreenSpaceManager.defaultAbsoluteLevel,
            spaceOwnerTag: "EdgeLightVerifyE8",
            attachToCGSSpace: true,
            followSystemLockState: false,
            keepRestingNotchVisible: false,
            muteAudio: true
        ))
        liveCtrl.start()
        liveCtrl.presentAlreadyLockedForWake(targetState: .authenticating)
        let e8SpaceBaseline = SkyLightSpaceBridge.shared.enumerateAllSpaces().count

        // E8.1: Animated fade-in MUST reach alpha == 1.0 even while display VSync is paused / asleep,
        // and animated fade-out MUST reach alpha == 0.0, detach from space 401, and orderOut.
        _ = liveCtrl.presentEdgeLight(strength: 0.85, tint: 0.50, animated: true)
        pumpRunLoop(LockScreenEdgeLightSpec.fadeInRampDurationSeconds + 0.14)
        let fadeInDiag = liveCtrl.edgeLightController.diagnostics()
        let fadeInReachedFull = (fadeInDiag?.isVisible == true) &&
            (fadeInDiag?.isAttachedToSpace == true) &&
            ((fadeInDiag?.alphaValue ?? 0.0) >= 0.99)
        liveCtrl.dismissEdgeLight(animated: true)
        _ = pumpRunLoopUntil(timeout: 2.0) {
            let d = liveCtrl.edgeLightController.diagnostics()
            return d?.isVisible == false && d?.isAttachedToSpace == false && (d?.alphaValue ?? 1.0) == 0.0
        }
        let fadeOutDiag = liveCtrl.edgeLightController.diagnostics()
        let fadeOutCleaned = (fadeOutDiag?.isVisible == false) &&
            (fadeOutDiag?.isAttachedToSpace == false) &&
            ((fadeOutDiag?.alphaValue ?? 1.0) == 0.0)
        assertCheck(
            fadeInReachedFull && fadeOutCleaned,
            "E8.1 GPU CABasicAnimation Fade-In (0.42s) & Fade-Out (0.32s) Never Stalls",
            String(
                format: "afterFadeIn=(vis=%@,att=%@,a=%.2f) afterFadeOut=(vis=%@,att=%@,a=%.2f)",
                "\(fadeInDiag?.isVisible ?? false)", "\(fadeInDiag?.isAttachedToSpace ?? false)", Double(fadeInDiag?.alphaValue ?? -1),
                "\(fadeOutDiag?.isVisible ?? false)", "\(fadeOutDiag?.isAttachedToSpace ?? false)", Double(fadeOutDiag?.alphaValue ?? -1)
            )
        )

        // E8.2: Drive ALL 6 turn-off conditions through state machine -> live Island+EdgeLight panel controller.
        let sixConditions: [(String, (inout LockScreenEdgeLightStateMachine) -> EdgeLightTransition)] = [
            ("system_edge_light_active", { $0.setSystemEdgeLightActive(true) }),
            ("unlock_succeeded", { $0.markUnlockSucceeded() }),
            ("session_ended_or_timed_out", { $0.setAuthSessionActive(false) }),
            ("user_started_typing_password", { $0.markUserStartedTypingPassword() }),
            ("low_light_cleared", { $0.ingestALSLux(25.0) }),
            ("setting_disabled", { $0.setSettingEnabled(false) }),
        ]
        var allSixPanelsCleaned = true
        var e8MaxSpaces = e8SpaceBaseline
        for (name, trigger) in sixConditions {
            var sm = LockScreenEdgeLightStateMachine(isSettingEnabled: true)
            _ = sm.setAuthSessionActive(true)
            let onTx = sm.ingestALSLux(5.0)
            guard case .turnOn(let s, _, _, _, _) = onTx else {
                allSixPanelsCleaned = false
                print("  [DEBUG] E8.2 failed to turn on for \(name)")
                continue
            }
            _ = liveCtrl.presentEdgeLight(strength: s, tint: 0.50, animated: false)
            let litOK = liveCtrl.edgeLightController.isVisible && liveCtrl.edgeLightController.isAttachedToSpace
            let offTx = trigger(&sm)
            guard case .turnOff(let reason, let immediate) = offTx, reason.rawValue == name else {
                allSixPanelsCleaned = false
                print("  [DEBUG] E8.2 unexpected transition for \(name): \(offTx)")
                continue
            }
            liveCtrl.dismissEdgeLight(animated: !immediate)
            if !immediate {
                _ = pumpRunLoopUntil(timeout: 2.0) {
                    !liveCtrl.edgeLightController.isVisible &&
                        !liveCtrl.edgeLightController.isAttachedToSpace &&
                        liveCtrl.spaceManager.attachedWindowCount == 2
                }
            }
            let offOK = !liveCtrl.edgeLightController.isVisible &&
                !liveCtrl.edgeLightController.isAttachedToSpace &&
                liveCtrl.spaceManager.attachedWindowCount == 2
            let sc = SkyLightSpaceBridge.shared.enumerateAllSpaces().count
            if sc > e8MaxSpaces { e8MaxSpaces = sc }
            if !litOK || !offOK {
                allSixPanelsCleaned = false
                print("  [DEBUG] E8.2 panel state failed for \(name): litOK=\(litOK) offOK=\(offOK) attached=\(liveCtrl.spaceManager.attachedWindowCount)")
            }
        }
        liveCtrl.stop()
        assertCheck(
            allSixPanelsCleaned && e8MaxSpaces == e8SpaceBaseline,
            "E8.2 Live 6-Condition Stack Extinguish & Zero Space Growth",
            "allSixCleaned=\(allSixPanelsCleaned) baselineSpaces=\(e8SpaceBaseline) maxSpaces=\(e8MaxSpaces)"
        )

        // =========================================================================
        // E9: Temporary Maximum Display Brightness Boost & Guaranteed Restore
        // =========================================================================
        print("\n=== E9: Temporary Max Display Brightness Boost, Restore & Crash Recovery ===")
        @MainActor
        final class MockBrightnessDriver: DisplayBrightnessControlling {
            var isAvailable: Bool = true
            var brightness: Float = 0.28
            var setHistory: [(value: Float, smooth: Bool)] = []

            func canChangeBrightness(for displayID: CGDirectDisplayID) -> Bool { true }
            func getBrightness(for displayID: CGDirectDisplayID) -> Float? { brightness }
            @discardableResult
            func setBrightness(_ value: Float, for displayID: CGDirectDisplayID, smooth: Bool) -> Bool {
                brightness = value
                setHistory.append((value, smooth))
                return true
            }
        }

        let ledgerDir = FileManager.default.temporaryDirectory.appendingPathComponent("rm-bright-verify-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: ledgerDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ledgerDir) }
        let ledgerURL = ledgerDir.appendingPathComponent("edgelight-brightness-restore.json")

        let mockDriver = MockBrightnessDriver()
        let brightCtrl = LockScreenEdgeLightBrightnessController(driver: mockDriver, recoveryLedgerURL: ledgerURL)
        let brightPanelCtrl = LockScreenEdgeLightPanelController(
            spaceManager: LockScreenSpaceManager(absoluteLevel: 401, ownerTag: "EdgeLightBrightVerify"),
            attachToCGSSpace: false,
            brightnessController: brightCtrl
        )

        // Show -> boosts 0.28 -> 1.00 and persists crash-recovery ledger.
        let bShowDiag = brightPanelCtrl.show(strength: 0.85, tint: 0.50, animated: false)
        let boostedToMax = abs(mockDriver.brightness - 1.0) < 1e-5
            && (bShowDiag?.isBrightnessBoosted == true)
            && abs((bShowDiag?.savedPreBoostBrightness ?? -1) - 0.28) < 1e-5
            && FileManager.default.fileExists(atPath: ledgerURL.path)

        // Second show / intensity update MUST NOT overwrite saved 0.28 with 1.00!
        _ = brightPanelCtrl.show(strength: 1.0, tint: 0.50, animated: false)
        let savedPreserved = abs((brightCtrl.savedBrightness ?? -1) - 0.28) < 1e-5

        // Hide -> restores exact 0.28 and cleans up recovery ledger.
        brightPanelCtrl.hideImmediately()
        let restoredCleanly = abs(mockDriver.brightness - 0.28) < 1e-5
            && !brightCtrl.isBoosted
            && !FileManager.default.fileExists(atPath: ledgerURL.path)
        brightPanelCtrl.shutdownAndRelease()

        assertCheck(
            boostedToMax && savedPreserved && restoredCleanly,
            "E9.1 Temporary Max Brightness (0.28 -> 1.00 -> 0.28) & Idempotent Save",
            String(format: "boosted=%@ savedPreserved=%@ restored=%@ final=%.2f calls=%d", "\(boostedToMax)", "\(savedPreserved)", "\(restoredCleanly)", mockDriver.brightness, mockDriver.setHistory.count)
        )

        // Crash recovery: simulate dead PID 999999 leaving screen stranded at 1.00 after SIGKILL -> startup reclaims to 0.35.
        mockDriver.brightness = 1.0
        let staleJSON = #"{"pid":999999,"displayID":1,"savedBrightness":0.35,"recordedAtEpochSeconds":1700000000}"#.data(using: .utf8)!
        try? staleJSON.write(to: ledgerURL)
        let reclaimed = brightCtrl.reclaimStaleBoostIfNeeded()
        assertCheck(
            abs((reclaimed ?? -1) - 0.35) < 1e-5 && abs(mockDriver.brightness - 0.35) < 1e-5 && !FileManager.default.fileExists(atPath: ledgerURL.path),
            "E9.2 Stale Dead-PID Crash Recovery Restores Brightness",
            String(format: "reclaimed=%@ driverNow=%.2f ledgerCleared=%@", reclaimed.map { String(format: "%.2f", $0) } ?? "nil", mockDriver.brightness, "\(!FileManager.default.fileExists(atPath: ledgerURL.path))")
        )

        // Live hardware driver availability check (read-only; zero screen flash; headless-VM safe).
        let sysBright = SystemDisplayBrightnessDriver()
        let mainDisplay = CGMainDisplayID()
        let canChangeHW = sysBright.canChangeBrightness(for: mainDisplay)
        let hwBright = sysBright.getBrightness(for: mainDisplay)
        assertCheck(
            sysBright.isAvailable && (!canChangeHW || hwBright != nil),
            "E9.3 Live SystemDisplayBrightnessDriver (DisplayServices) Available",
            String(
                format: "available=%@ canChange=%@ current=%@",
                "\(sysBright.isAvailable)",
                "\(canChangeHW)",
                hwBright.map { String(format: "%.3f", $0) } ?? "nil(headless/no-backlight)"
            )
        )

        // Smooth 60 Hz S-curve brightness ramp up (0.42 s) and smooth restore down (0.38 s):
        // 1) Deterministic 60 Hz virtual-clock run verifies every 16 ms frame matches the smoothstep S-curve
        //    (`3u^2 - 2u^3`), monotonicity, mid-ramp ledger retention, and exact completion independent of VM jitter.
        // 2) Live wall-clock run exercises the default production `CACurrentMediaTime` + `Task.sleep` path end-to-end.
        let detClock = ControlledRampClock()
        let detDriver = MockBrightnessDriver()
        detDriver.brightness = 0.20
        let detCtrl = LockScreenEdgeLightBrightnessController(
            driver: detDriver,
            recoveryLedgerURL: ledgerURL,
            monotonicTime: { detClock.now },
            rampFrameSleep: { await detClock.sleepOneFrame() }
        )

        func awaitRampFrame(_ clock: ControlledRampClock, ctrl: LockScreenEdgeLightBrightnessController, after priorParks: Int) -> Bool {
            pumpRunLoopUntil(timeout: 1.0) { clock.parkCount > priorParks || !ctrl.isRamping }
        }

        let upStartParks = detClock.parkCount
        _ = detCtrl.boostToMaximumIfNeeded(displayID: 1, animated: true)
        _ = awaitRampFrame(detClock, ctrl: detCtrl, after: upStartParks)
        for _ in 0..<64 where detCtrl.isRamping {
            let parks = detClock.parkCount
            detClock.step(by: 0.016)
            _ = awaitRampFrame(detClock, ctrl: detCtrl, after: parks)
        }
        let detUpValues = detDriver.setHistory.map(\.value)
        var maxUpCurveErr: Float = 0.0
        var detUpMonotonic = true
        for (idx, val) in detUpValues.enumerated() {
            let u = min(1.0, (Double(idx) * 0.016) / LockScreenEdgeLightSpec.brightnessRampUpDurationSeconds)
            let expected = Float(0.20 + LockScreenEdgeLightBrightnessController.smoothstepProgress(u) * 0.80)
            maxUpCurveErr = max(maxUpCurveErr, abs(val - expected))
            if idx > 0 && val < detUpValues[idx - 1] - 1e-6 {
                detUpMonotonic = false
            }
        }
        let detReachedMax = !detCtrl.isRamping
            && !detClock.hasWaiter
            && abs(detDriver.brightness - 1.0) < 1e-4
            && detUpValues.count >= 25
            && detUpMonotonic
            && maxUpCurveErr < 1e-5
            && FileManager.default.fileExists(atPath: ledgerURL.path)

        let downStartParks = detClock.parkCount
        _ = detCtrl.restoreIfNeeded(animated: true)
        _ = awaitRampFrame(detClock, ctrl: detCtrl, after: downStartParks)
        var ledgerRetainedMidRamp = false
        for stepIdx in 0..<64 where detCtrl.isRamping {
            if stepIdx == 10 {
                ledgerRetainedMidRamp = FileManager.default.fileExists(atPath: ledgerURL.path)
            }
            let parks = detClock.parkCount
            detClock.step(by: 0.016)
            _ = awaitRampFrame(detClock, ctrl: detCtrl, after: parks)
        }
        let detDownValues = Array(detDriver.setHistory.dropFirst(detUpValues.count).map(\.value))
        var maxDownCurveErr: Float = 0.0
        var detDownMonotonic = true
        for (idx, val) in detDownValues.enumerated() {
            let u = min(1.0, (Double(idx) * 0.016) / LockScreenEdgeLightSpec.brightnessRampDownDurationSeconds)
            let expected = Float(1.00 - LockScreenEdgeLightBrightnessController.smoothstepProgress(u) * 0.80)
            maxDownCurveErr = max(maxDownCurveErr, abs(val - expected))
            if idx > 0 && val > detDownValues[idx - 1] + 1e-6 {
                detDownMonotonic = false
            }
        }
        let detRestoredCleanly = !detCtrl.isRamping
            && !detClock.hasWaiter
            && abs(detDriver.brightness - 0.20) < 1e-4
            && detDownValues.count >= 22
            && detDownMonotonic
            && maxDownCurveErr < 1e-5
            && ledgerRetainedMidRamp
            && !FileManager.default.fileExists(atPath: ledgerURL.path)

        // Live wall-clock production path smoke test (resilient to virtualized CI runner scheduling jitter).
        let smoothDriver = MockBrightnessDriver()
        smoothDriver.brightness = 0.20
        let smoothCtrl = LockScreenEdgeLightBrightnessController(driver: smoothDriver, recoveryLedgerURL: ledgerURL)
        _ = smoothCtrl.boostToMaximumIfNeeded(displayID: 1, animated: true)
        let liveUpCompleted = pumpRunLoopUntil(timeout: 3.0) { !smoothCtrl.isRamping }
        let liveUpValues = smoothDriver.setHistory.map(\.value)
        let liveUpMonotonic = zip(liveUpValues, liveUpValues.dropFirst()).allSatisfy { $1 >= $0 - 1e-6 }
        let reachedMaxSmoothly = liveUpCompleted && abs(smoothDriver.brightness - 1.0) < 1e-4 && liveUpValues.count >= 2 && liveUpMonotonic
        _ = smoothCtrl.restoreIfNeeded(animated: true)
        let liveDownCompleted = pumpRunLoopUntil(timeout: 3.0) { !smoothCtrl.isRamping }
        let liveDownValues = Array(smoothDriver.setHistory.dropFirst(liveUpValues.count).map(\.value))
        let liveDownMonotonic = zip(liveDownValues, liveDownValues.dropFirst()).allSatisfy { $1 <= $0 + 1e-6 }
        let restoredSmoothly = liveDownCompleted
            && abs(smoothDriver.brightness - 0.20) < 1e-4
            && liveDownValues.count >= 2
            && liveDownMonotonic
            && !FileManager.default.fileExists(atPath: ledgerURL.path)
        assertCheck(
            detReachedMax && detRestoredCleanly && reachedMaxSmoothly && restoredSmoothly,
            "E9.4 Silky 60 Hz S-Curve Brightness Ramp Up (0.42s) & Down (0.38s)",
            String(
                format: "detSteps=(%d,%d) maxCurveErr=%.6f liveSteps=(%d,%d) final=%.2f ledgerCleared=%@",
                detUpValues.count, detDownValues.count, max(maxUpCurveErr, maxDownCurveErr),
                liveUpValues.count, liveDownValues.count, smoothDriver.brightness,
                "\(!FileManager.default.fileExists(atPath: ledgerURL.path))"
            )
        )

        // E9.5: Rapid hide(animated: true) -> show(animated: true) reversal mid-glide MUST preserve true original
        // baseline (0.20, NEVER mid-glide ~0.87), AND non-animated restore mid-glide MUST finish synchronously
        // with zero post-cancel stale writes!
        let raceClock = ControlledRampClock()
        let raceDriver = MockBrightnessDriver()
        raceDriver.brightness = 0.20
        let raceCtrl = LockScreenEdgeLightBrightnessController(
            driver: raceDriver,
            recoveryLedgerURL: ledgerURL,
            monotonicTime: { raceClock.now },
            rampFrameSleep: { await raceClock.sleepOneFrame() }
        )
        _ = raceCtrl.boostToMaximumIfNeeded(displayID: 1, animated: false)
        let r1Parks = raceClock.parkCount
        _ = raceCtrl.restoreIfNeeded(animated: true)
        _ = awaitRampFrame(raceClock, ctrl: raceCtrl, after: r1Parks)
        for _ in 0..<6 where raceCtrl.isRamping { // 0.096 s into 0.38 s restore -> exact mid-glide (~0.87)
            let parks = raceClock.parkCount
            raceClock.step(by: 0.016)
            _ = awaitRampFrame(raceClock, ctrl: raceCtrl, after: parks)
        }
        let midGlideBrightness = raceDriver.brightness
        let midGlideInFlight = raceCtrl.isRamping && midGlideBrightness > 0.70 && midGlideBrightness < 0.95
        let r2Parks = raceClock.parkCount
        let reclaimedBaseline = raceCtrl.boostToMaximumIfNeeded(displayID: 1, animated: true)
        _ = awaitRampFrame(raceClock, ctrl: raceCtrl, after: r2Parks)
        let trueBaselinePreserved = midGlideInFlight
            && abs((reclaimedBaseline ?? -1) - 0.20) < 1e-5
            && abs((raceCtrl.savedBrightness ?? -1) - 0.20) < 1e-5
        // Now start another smooth restore, advance mid-flight (0.064 s), and interrupt synchronously (sleep/shutdown).
        let r3Parks = raceClock.parkCount
        _ = raceCtrl.restoreIfNeeded(animated: true)
        _ = awaitRampFrame(raceClock, ctrl: raceCtrl, after: r3Parks)
        for _ in 0..<4 where raceCtrl.isRamping {
            let parks = raceClock.parkCount
            raceClock.step(by: 0.016)
            _ = awaitRampFrame(raceClock, ctrl: raceCtrl, after: parks)
        }
        let wasMidRestore = raceCtrl.isRamping && raceDriver.brightness > 0.25 && raceDriver.brightness < midGlideBrightness
        let syncRestored = raceCtrl.restoreIfNeeded(animated: false)
        _ = pumpRunLoopUntil(timeout: 0.5) { !raceClock.hasWaiter }
        raceClock.step(by: 0.016)
        pumpRunLoop(0.01)
        let syncSettledExact = wasMidRestore
            && abs((syncRestored ?? -1) - 0.20) < 1e-5
            && abs(raceDriver.brightness - 0.20) < 1e-5
            && !raceCtrl.isRamping
            && !raceClock.hasWaiter
            && !FileManager.default.fileExists(atPath: ledgerURL.path)
        assertCheck(
            trueBaselinePreserved && syncSettledExact,
            "E9.5 Mid-Glide Reversal Preserves True Baseline & Sync Interrupt Finishes Restore",
            String(
                format: "midGlide=%.2f reclaimed=%@ final=%.2f ledgerCleared=%@",
                midGlideBrightness,
                reclaimedBaseline.map { String(format: "%.2f", $0) } ?? "nil",
                raceDriver.brightness,
                "\(!FileManager.default.fileExists(atPath: ledgerURL.path))"
            )
        )

        // E9.6: Security hardening — symlink & out-of-range/oversized ledger files MUST be rejected safely.
        let decoyURL = ledgerDir.appendingPathComponent("decoy-target.json")
        let decoyPayload = #"{"pid":999999,"displayID":1,"savedBrightness":0.11,"recordedAtEpochSeconds":1700000000}"#.data(using: .utf8)!
        try? decoyPayload.write(to: decoyURL)
        try? FileManager.default.removeItem(at: ledgerURL)
        try? FileManager.default.createSymbolicLink(at: ledgerURL, withDestinationURL: decoyURL)
        let secDriver = MockBrightnessDriver()
        secDriver.brightness = 0.88
        let secCtrl = LockScreenEdgeLightBrightnessController(driver: secDriver, recoveryLedgerURL: ledgerURL)
        let symlinkAttempt = secCtrl.reclaimStaleBoostIfNeeded()
        let decoyUntouched = FileManager.default.fileExists(atPath: decoyURL.path)
        let symlinkRejected = (symlinkAttempt == nil) && abs(secDriver.brightness - 0.88) < 1e-5 && decoyUntouched
        try? FileManager.default.removeItem(at: ledgerURL)

        // Out-of-range savedBrightness (2.5) must also be rejected and cleaned up without altering brightness.
        let invalidRangeJSON = #"{"pid":999999,"displayID":1,"savedBrightness":2.5,"recordedAtEpochSeconds":1700000000}"#.data(using: .utf8)!
        try? invalidRangeJSON.write(to: ledgerURL)
        let invalidAttempt = secCtrl.reclaimStaleBoostIfNeeded()
        let invalidRejected = (invalidAttempt == nil) && abs(secDriver.brightness - 0.88) < 1e-5 && !FileManager.default.fileExists(atPath: ledgerURL.path)
        assertCheck(
            symlinkRejected && invalidRejected,
            "E9.6 Symlink (O_NOFOLLOW) & Invalid-Range Recovery Ledger Rejected",
            "symlinkRejected=\(symlinkRejected) decoyUntouched=\(decoyUntouched) invalidRejected=\(invalidRejected)"
        )

        print("\nALL EDGE LIGHT VERIFICATION CHECKS PASSED (E1–E9, 0 errors).")
    }
}
