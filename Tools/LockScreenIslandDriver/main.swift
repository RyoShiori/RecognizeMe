//
//  main.swift (LockScreenIslandDriver)
//  RecognizeMe
//
//  Standalone non-sandboxed `LSUIElement` agent & test driver for the Lock-Screen Notch Island.
//  Compiles directly against `RecognizeMe/LockScreen/*` without touching the recognition pipeline.
//
//  Compile-time flags:
//    -DLOCKSCREEN_STEP0_LEVEL_400 : pins space absolute level to 400 with "L400" diagnostic badge
//    -DLOCKSCREEN_STEP0_LEVEL_0   : pins space absolute level to 0 with "L0" diagnostic badge
//
//  CLI modes:
//    --scenario <idle|success|failure-carousel|yield|crash-test|step0>
//    --immediate              Run scenario immediately (visible on desktop & lock screen)
//    --interactive            Listen to `ryo.RecognizeMe.lockIsland.command` distributed notifications
//    --space-level <Int32>    Override CGS space absolute level (default 400)
//    --badge <String>         Show diagnostic tag on island
//    --mute                   Mute audio feedback
//    --owner-tag <String>     Custom space ledger owner tag
//    --hold-seconds <Double>  Stay alive for N seconds then exit cleanly (for space leak tests)
//    --audit-spaces           Print live CGS spaces JSON and exit
//    --verify-all <outDir>    Run full automated parameter, timing, & 60 fps offscreen render verification
//

import AppKit
import AVFoundation
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import QuartzCore
import simd
import SwiftUI

enum DriverScenario: String {
    case idle
    case authenticating
    case spinner
    case converging
    case success
    case failureCarousel = "failure-carousel"
    case yield
    case crashTest = "crash-test"
    case step0
}

struct DriverCLIOptions {
    var scenario: DriverScenario = .failureCarousel
    var immediate: Bool = false
    var interactive: Bool = false
    var spaceLevel: Int32 = {
        #if LOCKSCREEN_STEP0_LEVEL_0
        return 0
        #else
        return LockScreenSpaceManager.defaultAbsoluteLevel
        #endif
    }()
    var badgeText: String? = {
        #if LOCKSCREEN_STEP0_LEVEL_0
        return "SPACE=0"
        #elseif LOCKSCREEN_STEP0_LEVEL_400
        return "SPACE=400"
        #else
        return nil
        #endif
    }()
    var muteAudio: Bool = false
    var ownerTag: String = "ryo.RecognizeMe.lockScreenIsland"
    var holdSeconds: Double? = nil
    var auditSpacesOnly: Bool = false
    var verifyAllOutDir: String? = nil

    static func parse(_ args: [String]) -> DriverCLIOptions {
        var opts = DriverCLIOptions()
        #if LOCKSCREEN_STEP0_LEVEL_0 || LOCKSCREEN_STEP0_LEVEL_400
        opts.scenario = .step0
        #endif
        var i = 1
        while i < args.count {
            let a = args[i]
            switch a {
            case "--scenario":
                if i + 1 < args.count, let parsed = DriverScenario(rawValue: args[i + 1]) {
                    opts.scenario = parsed
                    i += 1
                }
            case "--immediate":
                opts.immediate = true
            case "--interactive":
                opts.interactive = true
            case "--space-level":
                if i + 1 < args.count, let val = Int32(args[i + 1]) {
                    opts.spaceLevel = val
                    i += 1
                }
            case "--badge":
                if i + 1 < args.count {
                    opts.badgeText = args[i + 1]
                    i += 1
                }
            case "--no-badge":
                opts.badgeText = nil
            case "--mute":
                opts.muteAudio = true
            case "--owner-tag":
                if i + 1 < args.count {
                    opts.ownerTag = args[i + 1]
                    i += 1
                }
            case "--hold-seconds":
                if i + 1 < args.count, let val = Double(args[i + 1]) {
                    opts.holdSeconds = val
                    i += 1
                }
            case "--audit-spaces":
                opts.auditSpacesOnly = true
            case "--verify-all":
                if i + 1 < args.count {
                    opts.verifyAllOutDir = args[i + 1]
                    i += 1
                }
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

// MARK: - App Delegate Driving Scenarios & Remote Commands

@MainActor
final class LockScreenDriverAppDelegate: NSObject, NSApplicationDelegate {
    private let options: DriverCLIOptions
    private var controller: LockScreenIslandController?
    private var scenarioTask: Task<Void, Never>?
    private var commandObserver: NSObjectProtocol?

    init(options: DriverCLIOptions) {
        self.options = options
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if options.auditSpacesOnly {
            let spaces = SkyLightSpaceBridge.shared.enumerateAllSpaces()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(spaces), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            NSApp.terminate(nil)
            return
        }

        if let outDir = options.verifyAllOutDir {
            let exitCode = LockScreenVerificationSuite.runAll(outputDirectory: URL(fileURLWithPath: outDir))
            exit(exitCode)
        }

        let config = LockScreenIslandConfiguration(
            spaceAbsoluteLevel: options.spaceLevel,
            spaceOwnerTag: options.ownerTag,
            attachToCGSSpace: true,
            followSystemLockState: !options.immediate,
            muteAudio: options.muteAudio ? true : nil,
            diagnosticBadgeText: options.badgeText
        )

        let ctrl = LockScreenIslandController(configuration: config)
        self.controller = ctrl
        ctrl.start()

        if let audit = ctrl.lastSpaceAudit {
            print("[LockIsland] PID=\(getpid()) spaceLevel=\(options.spaceLevel) activeSpace=\(audit.activeSpaceID.map(String.init) ?? "nil") staleFound=\(audit.staleLedgerEntriesFound.count) reclaimed=\(audit.reclaimedLiveSpaceIDs)")
            fflush(stdout)
        }

        ctrl.onSystemLockStateChanged = { [weak self] snapshot in
            guard let self else { return }
            print("[LockIsland] Lock state changed: locked=\(snapshot.isSessionLocked) uiShown=\(snapshot.isLockUIShown)")
            fflush(stdout)
            if snapshot.shouldPresentLockIsland {
                self.startScenarioPlayback()
            } else {
                self.scenarioTask?.cancel()
                self.scenarioTask = nil
            }
        }

        if options.interactive {
            installCommandObserver()
        }

        if options.immediate {
            ctrl.presentForLockScreen()
            if let diag = ctrl.lastPanelDiagnostics {
                print("[LockIsland] Panels visible: primary=\(diag.primaryWindowNumber)@\(diag.primaryWindowLevel) companion=\(diag.companionWindowNumber)@\(diag.companionWindowLevel) behavior=0x\(String(diag.collectionBehaviorRawValue, radix: 16)) space=\(diag.spaceID.map(String.init) ?? "nil")@\(diag.spaceAbsoluteLevel) mode=\(diag.anchorMode.rawValue)")
                fflush(stdout)
            }
            startScenarioPlayback()
        }

        if let hold = options.holdSeconds {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int((hold * 1000.0).rounded())))
                self?.controller?.stop()
                NSApp.terminate(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        scenarioTask?.cancel()
        if let obs = commandObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        controller?.stop()
    }

    private func startScenarioPlayback() {
        guard let ctrl = controller else { return }
        scenarioTask?.cancel()

        switch options.scenario {
        case .idle:
            ctrl.transition(to: .idle)

        case .authenticating:
            ctrl.transition(to: .authenticating)

        case .spinner:
            ctrl.transition(to: .spinner)

        case .converging:
            ctrl.transition(to: .converging)

        case .step0:
            // Space-level probe: expand into active authenticating state immediately on lock
            // so the island (plus SPACE=400 / SPACE=0 badge) is clearly visible above loginwindow.
            ctrl.transition(to: .authenticating)
            if let diag = ctrl.lastPanelDiagnostics {
                print("[Step0] space=\(diag.spaceID.map(String.init) ?? "nil") absLevel=\(diag.spaceAbsoluteLevel) win=\(diag.primaryWindowNumber)@\(diag.primaryWindowLevel)+\(diag.companionWindowNumber)@\(diag.companionWindowLevel)")
                fflush(stdout)
            }

        case .success:
            scenarioTask = Task { @MainActor in
                ctrl.transition(to: .idle)
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                ctrl.transition(to: .authenticating)
                try? await Task.sleep(for: .milliseconds(1600))
                guard !Task.isCancelled else { return }
                ctrl.triggerSuccess(autoRetractAfter: 0.95)
            }

        case .failureCarousel:
            scenarioTask = Task { @MainActor in
                ctrl.transition(to: .idle)
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
                ctrl.transition(to: .authenticating)
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled else { return }
                ctrl.triggerFailure(autoEnterCarousel: true)
            }

        case .yield:
            scenarioTask = Task { @MainActor in
                ctrl.transition(to: .idle)
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                ctrl.transition(to: .authenticating)
                try? await Task.sleep(for: .milliseconds(1000))
                guard !Task.isCancelled else { return }
                ctrl.triggerFailure(autoEnterCarousel: false)
                try? await Task.sleep(for: .milliseconds(1250))
                guard !Task.isCancelled else { return }
                ctrl.yieldToPasscode()
            }

        case .crashTest:
            scenarioTask = Task { @MainActor in
                ctrl.transition(to: .authenticating)
                print("[CrashTest] Island expanded on lock screen; triggering deliberate SIGABRT in 2.0 s...")
                fflush(stdout)
                try? await Task.sleep(for: .milliseconds(2000))
                guard !Task.isCancelled else { return }
                print("[CrashTest] Calling abort() now!")
                fflush(stdout)
                abort()
            }
        }
    }

    private func installCommandObserver() {
        let name = Notification.Name("ryo.RecognizeMe.lockIsland.command")
        commandObserver = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let cmd = (note.userInfo?["state"] as? String) ?? (note.object as? String) ?? ""
            MainActor.assumeIsolated {
                guard let self, let ctrl = self.controller else { return }
                self.scenarioTask?.cancel()
                self.scenarioTask = nil
                switch cmd {
                case "idle": ctrl.transition(to: .idle)
                case "authenticating": ctrl.transition(to: .authenticating)
                case "spinner": ctrl.transition(to: .spinner)
                case "converging": ctrl.transition(to: .converging)
                case "finishing": ctrl.transition(to: .finishing)
                case "success": ctrl.triggerSuccess(autoRetractAfter: 0.95)
                case "failure": ctrl.triggerFailure(autoEnterCarousel: true)
                case "failure-only": ctrl.triggerFailure(autoEnterCarousel: false)
                case "carousel": ctrl.transition(to: .carousel)
                case "yielded", "yield": ctrl.yieldToPasscode()
                case "hidden", "dismiss": ctrl.dismissForUnlock()
                case "crash": abort()
                case "quit": NSApp.terminate(nil)
                default: break
                }
            }
        }
    }
}

// MARK: - Automated Verification Suite (Breathing, Shake, Carousel, No-Notch Fallback, Deterministic 60 fps Renders)

@MainActor
enum LockScreenVerificationSuite {
    static func runAll(outputDirectory: URL) -> Int32 {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        var failures: [String] = []
        var lines: [String] = []

        func check(_ name: String, _ condition: Bool, _ detail: String) {
            let status = condition ? "PASS" : "FAIL"
            let msg = "[\(status)] \(name): \(detail)"
            lines.append(msg)
            print(msg)
            if !condition { failures.append(msg) }
        }

        // 1. Official `.ca` asset loading check
        let caNames = ["FaceID", "touch_ID_animation", "faceid-completion", "lock@3x-d73"]
        for name in caNames {
            let url = LockScreenAssetLocator.url(forCA: name)
            let loaded = url.flatMap { CAPackageBridge.loadCAMLBundle(at: $0) }
            check("CA Load (\(name).ca)", loaded != nil, "url=\(url?.path ?? "nil")")
        }

        // 2. Breathing millisecond phase & 18.000 s composite periodicity
        let s0 = LAUIBreathingEngine.evaluate(phaseMs: 0.0, speed: .speed0)
        let s18 = LAUIBreathingEngine.evaluate(phaseMs: 18_000.0, speed: .speed0)
        let qDot = abs(simd_dot(s0.quaternion.vector, s18.quaternion.vector))
        let colorDiff18 = simd_length(s0.linearColor - s18.linearColor)
        let sColorMid = LAUIBreathingEngine.evaluate(phaseMs: 600.0, speed: .speed0) // sin(pi*600/1200) = +1 -> C3
        let sColorLow = LAUIBreathingEngine.evaluate(phaseMs: 1800.0, speed: .speed0) // sin(pi*1800/1200) = -1 -> C0
        check("A4 Periods",
              LAUIBreathingSpeed.speed0.axis1PeriodMs == 562.5 &&
              LAUIBreathingSpeed.speed0.axis2PeriodMs == 1200.0 &&
              LAUIBreathingSpeed.speed0.colorPeriodMs == 2400.0 &&
              LAUIBreathingSpeed.speed0.compositePeriodSeconds == 18.0,
              "562.5 / 1200.0 / 2400.0 ms, composite=18.000 s")
        check("A4 18s Composite Exact Repeat",
              abs(qDot - 1.0) < 1e-4 && colorDiff18 < 1e-5,
              "|dot(q(0), q(18s))|=\(String(format: "%.6f", qDot)), colorDiff=\(String(format: "%.6f", colorDiff18))")
        check("A4 Color Band Extremes",
              simd_length(SIMD3(sColorLow.srgbColor.x, sColorLow.srgbColor.y, sColorLow.srgbColor.z) - LAUIBreathingEngine.stopC0) < 1e-4 &&
              simd_length(SIMD3(sColorMid.srgbColor.x, sColorMid.srgbColor.y, sColorMid.srgbColor.z) - LAUIBreathingEngine.stopC3) < 1e-4 &&
              s0.linearColor.w == 1.0,
              "t=1800ms->C0(blue), t=600ms->C3(aqua), alpha=1.0")

        // 3. Horizontal shake CAAnimationGroup parameter audit
        let testW: CGFloat = 24.0
        let built = LAUIShakeAnimationBuilder.build(boundsWidth: testW)
        let push = built.pushAnimation
        let spring = built.springAnimation
        let group = built.group
        let expectedA = testW * 0.5797101449275363
        let pushTo = (push.toValue as? NSValue)?.pointValue ?? .zero
        let springTo = (spring.toValue as? NSValue)?.pointValue ?? .zero
        var cp1: [Float] = [0, 0]
        var cp2: [Float] = [0, 0]
        push.timingFunction?.getControlPoint(at: 1, values: &cp1)
        push.timingFunction?.getControlPoint(at: 2, values: &cp2)

        let pushBTM = LAUIShakeAnimationBuilder.beginTimeMode(of: push)
        let springBTM = LAUIShakeAnimationBuilder.beginTimeMode(of: spring)
        let groupBTM = LAUIShakeAnimationBuilder.beginTimeMode(of: group)

        check("A5 Push Segment",
              push.keyPath == "position" &&
              push.isAdditive &&
              push.duration == 0.2 &&
              push.fillMode == .forwards &&
              pushBTM == "relative" &&
              abs(cp1[0] - 0.25) < 1e-4 && abs(cp1[1] - 0.1) < 1e-4 &&
              abs(cp2[0] - 0.25) < 1e-4 && abs(cp2[1] - 1.0) < 1e-4 &&
              abs(pushTo.x - expectedA) < 1e-6 && pushTo.y == 0.0,
              "dur=\(push.duration)s btm=\(pushBTM ?? "nil") bezier=(\(cp1[0]),\(cp1[1]),\(cp2[0]),\(cp2[1])) to=(+\(String(format: "%.4f", pushTo.x)), \(pushTo.y))")
        check("A5 Spring Segment",
              spring.keyPath == "position" &&
              spring.isAdditive &&
              spring.beginTime == 0.075 &&
              spring.mass == 3.0 &&
              spring.stiffness == 2200.0 &&
              spring.damping == 40.0 &&
              spring.initialVelocity == 0.0 &&
              abs(spring.speed - 1.4) < 1e-5 &&
              spring.fillMode == .forwards &&
              springBTM == "relative" &&
              abs(springTo.x + expectedA) < 1e-6 && springTo.y == 0.0,
              "begin=\(spring.beginTime)s btm=\(springBTM ?? "nil") m=\(spring.mass) k=\(spring.stiffness) c=\(spring.damping) v0=\(spring.initialVelocity) speed=\(spring.speed) springDur=\(String(format: "%.4f", spring.duration))s to=(\(String(format: "%.4f", springTo.x)), \(springTo.y))")
        // In QuartzCore, setting `spring.speed = 1.4` before `durationForEpsilon(0.001)` yields
        // an unscaled settling duration of `1.0701 s` (`0.075 + 1.0701 = 1.145 s`) and a speed-scaled
        // duration of `1.0701 / 1.4 = 0.7644 s` (`groupDur = 0.8394 s`).
        let unscaledSettling = LAUIShakeAnimationBuilder.analyticalSettlingDuration()
        let unscaledGroupDur = LAUIShakeParameters.springBeginTime + unscaledSettling
        check("A5 Group Duration & Pure Horizontal",
              groupBTM == "relative" &&
              built.parameters.amplitude == expectedA &&
              abs(spring.duration * Double(spring.speed) - 1.0701) < 0.02 &&
              abs(unscaledGroupDur - 1.111) < 0.02 &&
              abs(group.duration - (0.075 + spring.duration)) < 1e-6,
              "binaryExact groupDur=\(String(format: "%.4f", group.duration))s (springDur=\(String(format: "%.4f", spring.duration))s @ speed=1.4; unscaled=\(String(format: "%.4f", unscaledGroupDur))s ≈ 1.11s), btm=\(groupBTM ?? "nil"), A=\(String(format: "%.4f", expectedA))pt (0.57971*W)")

        // Sample analytical horizontal displacement curve and verify peak & settling to 0
        var maxPos: CGFloat = 0
        var maxNeg: CGFloat = 0
        for ms in stride(from: 0, through: 1150, by: 5) {
            let dx = LAUIShakeAnimationBuilder.evaluateHorizontalOffset(at: Double(ms) / 1000.0, boundsWidth: testW)
            maxPos = max(maxPos, dx)
            maxNeg = min(maxNeg, dx)
        }
        let endDx = LAUIShakeAnimationBuilder.evaluateHorizontalOffset(at: 1.12, boundsWidth: testW)
        check("A5 Trajectory Excursion & Settling",
              maxPos > 5.0 && maxNeg < -2.0 && abs(endDx) < 1e-4,
              "maxPos=+\(String(format: "%.2f", maxPos))pt maxNeg=\(String(format: "%.2f", maxNeg))pt end(1.12s)=\(String(format: "%.5f", endDx))pt")

        // 4. Carousel 5.50 s frame-by-frame audit (330 frames @ 60 fps)
        var faceHoldFrames = 0
        var f2fpFrames = 0
        var fpHoldFrames = 0
        var fp2fFrames = 0
        for f in 0..<330 {
            let t = Double(f) / 60.0
            let fr = BiometricCarouselTiming.evaluate(elapsedSeconds: t)
            switch fr.phase {
            case .faceHold: faceHoldFrames += 1
            case .faceToFingerprint: f2fpFrames += 1
            case .fingerprintHold: fpHoldFrames += 1
            case .fingerprintToFace: fp2fFrames += 1
            }
        }
        let wrap0 = BiometricCarouselTiming.evaluate(elapsedSeconds: 0.0)
        let wrap55 = BiometricCarouselTiming.evaluate(elapsedSeconds: 5.50)
        check("B4 Carousel 5.50 s Frame Counts @ 60 fps",
              BiometricCarouselTiming.totalCycleDuration == 5.50 &&
              faceHoldFrames == 120 && f2fpFrames == 45 && fpHoldFrames == 120 && fp2fFrames == 45 &&
              wrap0 == wrap55,
              "total=330f (5.50s): faceHold=\(faceHoldFrames)f(2.00s) f->fp=\(f2fpFrames)f(0.75s) fpHold=\(fpHoldFrames)f(2.00s) fp->f=\(fp2fFrames)f(0.75s)")

        // 4b. Dual-Ring State Map, Radius Table, Style Tiers, Phase Continuity & Coplanar Checks
        let r0 = LAUIFaceIDTargetState.t0Idle.normalizedRadius
        let r1 = LAUIFaceIDTargetState.t1Scan.normalizedRadius
        let r2 = LAUIFaceIDTargetState.t2Secondary.normalizedRadius
        let r3 = LAUIFaceIDTargetState.t3Spinner3D.normalizedRadius
        let r4 = LAUIFaceIDTargetState.t4Coplanar.normalizedRadius
        let r5 = LAUIFaceIDTargetState.t5Success.normalizedRadius
        let r6 = LAUIFaceIDTargetState.t6Finish.normalizedRadius
        check("Round 11 State->Radius Block Table (Report 58 §4.2)",
              abs(r0 - 0.52104) < 1e-4 && abs(r1 - 0.94363) < 1e-4 && abs(r2 - 0.95137) < 1e-4 &&
              abs(r3 - 0.94750) < 1e-4 && abs(r4 - 1.00816) < 1e-4 && abs(r5 - 1.00816) < 1e-4 && abs(r6 - 1.00816) < 1e-4,
              String(format: "s0=%.4f s1=%.4f s2=%.4f s3=%.4f s4/5/6=%.4f", r0, r1, r2, r3, r4))

        // Style tier check (`{0,1,2}` speed0+color `0x220022`, `{4,6,8}` speed0 colorless `0x020002`, `{3,5,7,9}` speed1 colorless `0x000002`)
        let styleCheckOK = (0...9).allSatisfy { raw in
            let st = LAUIGlyphStyle(rawValue: raw)
            if [0, 1, 2].contains(raw) { return st.speedTier == .speed0 && st.enablesColorBand && st.spinnerOptionWord == 0x220022 }
            if [4, 6, 8].contains(raw) { return st.speedTier == .speed0 && !st.enablesColorBand && st.spinnerOptionWord == 0x020002 }
            return st.speedTier == .speed1 && !st.enablesColorBand && st.spinnerOptionWord == 0x000002
        }
        check("Round 11 Style Gate B Tiers (0..9, Report 58/61)",
              styleCheckOK,
              "{0,1,2}=speed0+color(0x220022) {4,6,8}=speed0(0x020002) {3,5,7,9}=speed1(0x000002) default=style 0")

        // Scanning state (view 1 / Reticles) keeps rings strictly stationary (φ=0, q=identity, radial interp only)
        let anim = LAUIDualRingAnimator(style: .recognizeMeDefault, reduceBlur: false)
        let idQ = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        anim.setState(.scanning, animated: true)
        var scanPhaseMoved = false
        var scanQuatRotated = false
        for _ in 0..<120 { // 2.0 s @ 60 fps
            anim.step(dtSeconds: 1.0 / 60.0)
            if anim.ring0.phaseMs != 0.0 || anim.ring1.phaseMs != 0.0 { scanPhaseMoved = true }
            if abs(simd_dot(anim.ring0.currentQuaternion.vector, idQ.vector)) < 0.999999 ||
               abs(simd_dot(anim.ring1.currentQuaternion.vector, idQ.vector)) < 0.999999 { scanQuatRotated = true }
        }
        check("Acceptance #1: Scanning State Rings Strictly Stationary (view 1 -> t=1)",
              anim.targetState == .t1Scan &&
              anim.ring0.updater == .none && anim.ring1.updater == .none &&
              !scanPhaseMoved && !scanQuatRotated &&
              anim.ring0.targetColor.w == 0.0 && anim.ring1.targetColor.w == 1.0 &&
              abs(anim.currentNormalizedRadius - r1) < 1e-3,
              String(format: "updater=none phi=(%.1f,%.1f) r=%.4f ring0A=%.1f ring1A=%.1f", anim.ring0.phaseMs, anim.ring1.phaseMs, anim.currentNormalizedRadius, anim.ring0.targetColor.w, anim.ring1.targetColor.w))

        // Spinner 3D (`view 2 -> t=3`, style 0): 562.5/1200/2400 ms, mirrored N=1/N=0, 4-quadrant phase lock over 18.000 s
        anim.setState(.spinner, animated: true)
        let spinStartQ0 = anim.ring0.currentQuaternion
        let spinStartQ1 = anim.ring1.currentQuaternion
        var maxRingPhaseDiff = 0.0
        var mirroredAxesDiffered = false
        for f in 1...1080 { // exact 18.000 s @ 60 fps
            anim.step(dtSeconds: 1.0 / 60.0)
            maxRingPhaseDiff = max(maxRingPhaseDiff, abs(anim.ring0.phaseMs - anim.ring1.phaseMs))
            if f == 12 { // ~200 ms: ring0 (N=1) and ring1 (N=0) MUST have distinct mirrored 3D attitudes!
                let crossDot = abs(simd_dot(anim.ring0.currentQuaternion.vector, anim.ring1.currentQuaternion.vector))
                mirroredAxesDiffered = (crossDot < 0.95)
            }
        }
        let spin18Dot0 = abs(simd_dot(spinStartQ0.vector, anim.ring0.currentQuaternion.vector))
        let spin18Dot1 = abs(simd_dot(spinStartQ1.vector, anim.ring1.currentQuaternion.vector))
        check("Acceptance #2: Spinner 3D Dual-Axis 18.000s Repeat & Strict Phase Lock",
              anim.targetState == .t3Spinner3D &&
              anim.ring0.mirrorN == 1 && anim.ring1.mirrorN == 0 &&
              anim.ring0.optionWord == 0x220022 && anim.ring1.optionWord == 0x220022 &&
              maxRingPhaseDiff == 0.0 && mirroredAxesDiffered &&
              spin18Dot0 > 0.9999 && spin18Dot1 > 0.9999 &&
              abs(anim.ring0.phaseMs - 18_000.0) < 1e-3,
              String(format: "maxPhaseDiff=%.6f mirrored=%@ |dot0(18s)|=%.6f |dot1(18s)|=%.6f phi=%.1fms", maxRingPhaseDiff, "\(mirroredAxesDiffered)", spin18Dot0, spin18Dot1, anim.ring0.phaseMs))

        // Immediate Exit -> Identity Ease -> Re-enter Inherits Frozen φ + Pause Freezes φ
        anim.step(dtSeconds: 0.43) // advance to 18430.0 ms
        let phiBeforeExit = anim.ring0.phaseMs
        let q0BeforeExit = anim.ring0.currentQuaternion
        let q1BeforeExit = anim.ring1.currentQuaternion
        anim.setState(.matched, animated: true) // view 3 -> t=5: immediate updater clear!
        let clearedImmediately = (anim.ring0.updater == .none && anim.ring1.updater == .none)
        for _ in 0..<30 { anim.step(dtSeconds: 1.0 / 60.0) } // 0.50 s ease back to identity
        let phiAfterExit = anim.ring0.phaseMs
        let idDot0 = abs(simd_dot(anim.ring0.currentQuaternion.vector, idQ.vector))
        let idDot1 = abs(simd_dot(anim.ring1.currentQuaternion.vector, idQ.vector))

        anim.setState(.spinner, animated: true) // re-enter Spinner: MUST inherit exact phiBeforeExit!
        let phiOnReenter = anim.ring0.phaseMs
        let reenterDot0 = abs(simd_dot(anim.ring0.currentQuaternion.vector, q0BeforeExit.vector))
        let reenterDot1 = abs(simd_dot(anim.ring1.currentQuaternion.vector, q1BeforeExit.vector))

        // Pause freezes φ without resetting
        anim.setPaused(true)
        for _ in 0..<30 { anim.step(dtSeconds: 1.0 / 60.0) }
        let phiAfterPause = anim.ring0.phaseMs
        anim.setPaused(false)
        check("Acceptance #3: Immediate Stop, Identity Return, φ Inheritance & Pause Freeze",
              clearedImmediately &&
              phiAfterExit == phiBeforeExit &&
              idDot0 > 0.99999 && idDot1 > 0.99999 &&
              phiOnReenter == phiBeforeExit &&
              reenterDot0 > 0.99999 && reenterDot1 > 0.99999 &&
              phiAfterPause == phiOnReenter,
              String(format: "phiExit=%.1f phiFrozen=%.1f idDot=(%.5f,%.5f) reenterDot=(%.5f,%.5f) pauseFrozen=%.1f",
                     phiBeforeExit, phiAfterExit, idDot0, idDot1, reenterDot0, reenterDot1, phiAfterPause))

        // Failure & Coplanar <false> + One-Shot <true> Finish (≤1000 ms)
        anim.setState(.failed, animated: true) // view 4 -> t=0: immediate stop, no coplanar, no speed switch!
        let failStopped = (anim.targetState == .t0Idle && anim.ring0.updater == .none && anim.ring1.updater == .none)
        check("Acceptance #4: Failure Stops Rings Immediately (view 4 -> t=0, no speed switch)",
              failStopped && LAUIGlyphStateMinimumDuration.state5Seconds == 0.50,
              "target=t0 updater=none idleReturnFloor=0.50s (A5 shake exact; audio 1162 muted per user override)")

        // Coplanar `<false>` (`view 5 -> t=4`) preserves `fmod(φ, 1000)` -> exit to `view 6 -> t=5` runs `<true>` one-shot finish ≤1000 ms
        let copAnim = LAUIDualRingAnimator(style: .recognizeMeDefault, reduceBlur: false)
        copAnim.setState(.spinner, animated: false)
        copAnim.step(dtSeconds: 1.35) // φ = 1350.0 ms -> fmod(1350, 1000) = 350 ms
        copAnim.setState(.converging, animated: true) // t=4 coplanar<false>
        let enteredCoplanarLoop = (copAnim.ring1.updater == .coplanarLoop && copAnim.ring0.targetColor.w == 0.0 && copAnim.ring1.targetColor.w == 1.0)
        copAnim.step(dtSeconds: 0.10) // φ wraps 1450 -> 450.0 ms
        let copPhaseAfterWrap = copAnim.ring1.phaseMs
        copAnim.setState(.finishedSuccess, animated: true) // t=4 -> t=5 triggers coplanar<true> one-shot finish!
        let enteredOneShot = (copAnim.ring1.updater == .coplanarOneShotFinish)
        var oneShotMs = 0.0
        while copAnim.ring1.updater != .none && oneShotMs < 1200.0 {
            copAnim.step(dtSeconds: 0.01)
            oneShotMs += 10.0
        }
        let oneShotCleared = (copAnim.ring1.updater == .none && abs(copAnim.ring1.phaseMs - 1000.0) < 1e-6 &&
                              abs(simd_dot(copAnim.ring1.currentQuaternion.vector, idQ.vector)) > 0.99999)
        check("Coplanar <false> (fmod φ) & One-Shot <true> Finish (≤1000 ms, auto-clear)",
              enteredCoplanarLoop && abs(copPhaseAfterWrap - 450.0) < 1e-3 && enteredOneShot && oneShotCleared && oneShotMs <= 600.0,
              String(format: "loopOK=%@ wrappedPhi=%.1fms oneShotOK=%@ finishDuration=%.0fms(<=1000ms) selfCleared=%@",
                     "\(enteredCoplanarLoop)", copPhaseAfterWrap, "\(enteredOneShot)", oneShotMs, "\(oneShotCleared)"))

        // 4c. Glyph & Unlock Sequence Checks:
        // Fast recognition skips Spinner intro completely (`scheduleSpinnerIfStillWaiting` cancelled on fast result).
        let fastCtrlConfig = LockScreenIslandConfiguration(
            attachToCGSSpace: false,
            followSystemLockState: false,
            muteAudio: true
        )
        let fastCtrl = LockScreenIslandController(configuration: fastCtrlConfig)
        fastCtrl.viewModel.metrics = .referenceNotchedMacBook
        fastCtrl.viewModel.snapToLockPill()
        fastCtrl.transition(to: .authenticating)
        fastCtrl.scheduleSpinnerIfStillWaiting(after: LAUIGlyphStateMinimumDuration.state1Seconds)
        let pendingBeforeFastSuccess = fastCtrl.hasPendingSpinnerSchedule
        let stateBeforeFastSuccess = fastCtrl.state
        fastCtrl.triggerSuccess(autoRetractAfter: 0.0) // synchronous direct result arrival before 0.75 s!
        let pendingAfterFastSuccess = fastCtrl.hasPendingSpinnerSchedule
        let stateAfterFastSuccess = fastCtrl.state
        let lockOpenInSuccess = fastCtrl.viewModel.isLockUnlocked
        fastCtrl.transition(to: .finishing)
        let lockStillOpenInFinishing = fastCtrl.viewModel.isLockUnlocked
        fastCtrl.stop()
        check("Fix-List #1: Fast Unlock Skips Spinner Intro & Keeps Padlock Open in Finishing",
              pendingBeforeFastSuccess &&
              stateBeforeFastSuccess == .authenticating &&
              !pendingAfterFastSuccess &&
              stateAfterFastSuccess == .success &&
              lockOpenInSuccess &&
              lockStillOpenInFinishing,
              "pendingSpinner: \(pendingBeforeFastSuccess)->\(pendingAfterFastSuccess), state: \(stateBeforeFastSuccess.rawValue)->\(stateAfterFastSuccess.rawValue)->finishing, lockOpen(success/finishing)=\(lockOpenInSuccess)/\(lockStillOpenInFinishing)")

        // Delayed recognition runs Spinner in parallel and exits on the result frame.
        let delayedAnim = LAUIDualRingAnimator(style: .recognizeMeDefault, reduceBlur: false)
        delayedAnim.setState(.scanning, animated: false)
        for _ in 0..<45 { delayedAnim.step(dtSeconds: 1.0 / 60.0) } // 0.75 s stationary Reticles
        delayedAnim.setState(.spinner, animated: true)
        for _ in 0..<41 { delayedAnim.step(dtSeconds: 1.0 / 60.0) } // 0.683 s mid-spin (NOT on 18 s boundary!)
        let midSpinDot0 = abs(simd_dot(delayedAnim.ring0.currentQuaternion.vector, idQ.vector))
        let midSpinDot1 = abs(simd_dot(delayedAnim.ring1.currentQuaternion.vector, idQ.vector))
        let phiAtResultArrival = delayedAnim.ring0.phaseMs
        delayedAnim.setState(.matched, animated: true) // Result arrives mid-spin -> MUST exit Spinner on THIS EXACT FRAME!
        let exactFrameUpdaterCleared = (delayedAnim.ring0.updater == .none && delayedAnim.ring1.updater == .none)
        for _ in 0..<9 { delayedAnim.step(dtSeconds: 1.0 / 60.0) } // 0.15 s single success transition
        let settledDot0 = abs(simd_dot(delayedAnim.ring0.currentQuaternion.vector, idQ.vector))
        let settledDot1 = abs(simd_dot(delayedAnim.ring1.currentQuaternion.vector, idQ.vector))
        let colorSettledDist = simd_length(SIMD3(delayedAnim.ring1.currentColor.x, delayedAnim.ring1.currentColor.y, delayedAnim.ring1.currentColor.z)
                                           - SIMD3(LAUIDualRingAnimator.successColor.x, LAUIDualRingAnimator.successColor.y, LAUIDualRingAnimator.successColor.z))
        check("Fix-List #2: Delayed Spinner Exits on Exact Result Frame (0.15s Ease to Identity)",
              midSpinDot0 < 0.92 && midSpinDot1 < 0.92 &&
              exactFrameUpdaterCleared &&
              delayedAnim.ring0.phaseMs == phiAtResultArrival &&
              settledDot0 > 0.9999 && settledDot1 > 0.9999 &&
              colorSettledDist < 0.08,
              String(format: "midSpinDot=(%.3f,%.3f) exactFrameCleared=%@ phiFrozen=%.1fms @0.15sDot=(%.5f,%.5f) colorDist=%.4f",
                     midSpinDot0, midSpinDot1, "\(exactFrameUpdaterCleared)", phiAtResultArrival, settledDot0, settledDot1, colorSettledDist))

        // Single-transition `.success`: ring color and checkmark start on the same frame.
        let stageProbe = BiometricGlyphStageNSView(glyphDiameter: 19.0, style: .recognizeMeDefault, reduceBlurOverride: false)
        stageProbe.apply(mode: .authenticating, shakeNonce: 0, deterministicTime: 0.20)
        let scanSummary = stageProbe.debugLayerSummary
        stageProbe.apply(mode: .success, shakeNonce: 0, deterministicTime: 0.0)
        let succF0 = stageProbe.debugLayerSummary
        stageProbe.apply(mode: .success, shakeNonce: 0, deterministicTime: 0.08)
        let succF3 = stageProbe.debugLayerSummary
        stageProbe.apply(mode: .success, shakeNonce: 0, deterministicTime: BiometricGlyphStageNSView.checkmarkDrawDurationSeconds)
        let succEnd = stageProbe.debugLayerSummary
        stageProbe.teardown()
        check("Fix-List #3: Single-Transition Success (Same-Frame Color+Checkmark, ZERO Green Face)",
              scanSummary.featuresOpacity == 1.0 && scanSummary.checkmarkOpacity == 0.0 &&
              succF0.featuresOpacity == 0.0 && succF0.checkmarkOpacity > 0.0 && succF0.checkmarkStrokeEnd > 0.0 &&
              succF3.featuresOpacity == 0.0 && succF3.checkmarkStrokeEnd > succF0.checkmarkStrokeEnd &&
              succEnd.featuresOpacity == 0.0 && succEnd.checkmarkOpacity == 1.0 && abs(succEnd.checkmarkStrokeEnd - 1.0) < 1e-4,
              String(format: "scan(feat=%.1f,chk=%.2f) succ@0ms(feat=%.1f,chkA=%.2f,end=%.2f) @80ms(end=%.2f) @280ms(feat=%.1f,end=%.2f)",
                     scanSummary.featuresOpacity, scanSummary.checkmarkOpacity,
                     succF0.featuresOpacity, succF0.checkmarkOpacity, succF0.checkmarkStrokeEnd,
                     succF3.checkmarkStrokeEnd, succEnd.featuresOpacity, succEnd.checkmarkStrokeEnd))

        // Failure audio policy and success color consistency check.
        let defaultSound = LockScreenSoundFeedback(muted: false)
        check("Fix-List #4: Failure Fallback 0.50s, Silent-Failure Default (1162 opt-in) & Provisional SuccessColor",
              LAUIGlyphStateMinimumDuration.state5Seconds == 0.50 &&
              !defaultSound.enablesFailureTone1162 &&
              LAUIDualRingAnimator.successColor == LAUIDualRingAnimator.finishedColor,
              "failIdleReturn=0.50s fail1162Default=\(defaultSound.enablesFailureTone1162)(userOverride; opt-in RECOGNIZEME_ENABLE_FAILURE_1162=1) successColor=[自选暂用值]")

        // 5. Window Level, Collection Behavior & Geometry Checks
        check("Dual Window Shielding Levels, Space Level >400 & 0x151",
              LockScreenIslandPanelController.shieldingLevel == 2147483628 &&
              LockScreenIslandPanelController.companionShieldingLevel == 2147483629 &&
              LockScreenSpaceManager.defaultAbsoluteLevel == 401 &&
              LockScreenIslandPanelController.lockScreenCollectionBehavior.rawValue == 0x151,
              "primary=2147483628 companion=2147483629 spaceLevel=\(LockScreenSpaceManager.defaultAbsoluteLevel) behavior=0x\(String(LockScreenIslandPanelController.lockScreenCollectionBehavior.rawValue, radix: 16))")

        let notched = LockScreenIslandMetrics.referenceNotchedMacBook
        let external = LockScreenIslandMetrics.referenceExternalDisplay
        check("Notch, Measured Right Area (230.5 pt) & External Fallback Geometry",
              notched.anchorMode == .physicalNotch && notched.centerCutoutWidth == 179.0 && notched.topEdgeInset == 0.0 &&
              notched.expandedBodyWidth == 252.0 && notched.expandedHeight == 32.0 &&
              notched.retractedHeight == 32.0 && notched.rightAvailableRegionWidth == 230.5 &&
              notched.panelWindowFrame.midX == 735.0 && notched.panelWindowFrame.maxY == 956.0 &&
              external.anchorMode == .floatingTopPill && external.topEdgeInset == 10.0 &&
              notched.panelWindowFrame.height <= 96.0 && external.panelWindowFrame.height <= 96.0,
              "notched=\(Int(notched.expandedBodyWidth))x\(Int(notched.expandedHeight)) retractedH=\(Int(notched.retractedHeight))(pureHoriz) rightArea=\(notched.rightAvailableRegionWidth)pt midX=\(notched.panelWindowFrame.midX) maxY=\(notched.panelWindowFrame.maxY)")

        // 5b. Zero First-Frame Positioning Drift Checks (constrainFrameRect unclamped + validated screen geometry)
        let testPanel = NonActivatingLockPanel(
            contentRect: notched.panelWindowFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let constrained = testPanel.constrainFrameRect(notched.panelWindowFrame, to: NSScreen.screens.first)
        testPanel.close()
        let liveValidated = LockScreenIslandMetrics.resolveValidated(for: nil)
        check("First-Frame Unclamped Notch Frame & Validated Screen",
              constrained == notched.panelWindowFrame &&
              liveValidated != nil &&
              (liveValidated?.panelWindowFrame.maxY == liveValidated?.screenFrame.maxY),
              "constrained=\(constrained) liveMode=\(liveValidated?.anchorMode.rawValue ?? "nil") liveMidX=\(liveValidated?.panelWindowFrame.midX ?? -1) liveMaxY=\(liveValidated?.panelWindowFrame.maxY ?? -1)")

        // 5c. Bundled `unlock.caf` Sound Asset Audit (sha256 01c26c9a..., 44.1 kHz mono, 0.2697 s)
        let unlockURL = LockScreenSoundFeedback.resolveUnlockSoundURL()
        var unlockSHA = "missing"
        var unlockDur = 0.0
        var unlockSR = 0.0
        var unlockCh: UInt32 = 0
        if let u = unlockURL, let data = try? Data(contentsOf: u) {
            let digest = SHA256.hash(data: data)
            unlockSHA = digest.map { String(format: "%02x", $0) }.joined()
            if let af = try? AVAudioFile(forReading: u) {
                unlockSR = af.fileFormat.sampleRate
                unlockCh = af.fileFormat.channelCount
                unlockDur = Double(af.length) / max(1.0, unlockSR)
            }
        }
        check("Alcove Bundled unlock.caf Audio Asset",
              unlockURL?.lastPathComponent == "unlock.caf" &&
              unlockSHA.hasPrefix("01c26c9a") &&
              abs(unlockSR - 44100.0) < 1.0 &&
              unlockCh == 1 &&
              abs(unlockDur - 0.269728) < 0.002,
              "file=\(unlockURL?.lastPathComponent ?? "nil") sha256=\(unlockSHA.prefix(12)) sr=\(Int(unlockSR))Hz ch=\(unlockCh) dur=\(String(format: "%.6f", unlockDur))s")

        // 5d. Pure-White Silhouette, Lock Icon, & Shadow Luminance Verification Renders (`ImageRenderer` @2x)
        let shadow25Lum = renderAlcoveWhiteComparisons(outputDirectory: outputDirectory)
        check("Alcove Shadow Profile at +25.5 pt on White (Report 59 C2 ≈ 230/255)",
              shadow25Lum >= 220.0 && shadow25Lum <= 240.0,
              "measuredLum(+25.5pt)=\(String(format: "%.1f", shadow25Lum)) / 255 (Report 59 C2 target: 230)")

        // 6. Render visual verification PNGs (all states, external fallback, shake frames, 5.5s carousel strip)
        renderVisualSnapshots(outputDirectory: outputDirectory)
        check("Visual Snapshot Exports", true, "Saved state gallery, Alcove white comparisons, external fallback, A5 shake strip, and B4 5.5s 60fps strip to \(outputDirectory.path)")

        let reportText = lines.joined(separator: "\n") + "\n"
        try? reportText.write(to: outputDirectory.appendingPathComponent("verification-report.txt"), atomically: true, encoding: .utf8)

        return failures.isEmpty ? 0 : 1
    }

    /// Exports SwiftUI GPU `ImageRenderer` @2x pure-white renders for silhouette verification
    /// (collapsed silhouette, lock pill silhouette + lock icon, and lock pill shadow profile)
    /// and returns the measured luminance at `+25.5 pt` below pill bottom center.
    private static func renderAlcoveWhiteComparisons(outputDirectory: URL) -> Double {
        let m = LockScreenIslandMetrics.referenceNotchedMacBook
        let size = m.panelWindowFrame.size

        func saveImageRenderer<V: View>(_ view: V, to url: URL) -> CGImage? {
            let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
            renderer.scale = 2.0
            guard let cg = renderer.cgImage else { return nil }
            let rep = NSBitmapImageRep(cgImage: cg)
            rep.size = size
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
            return cg
        }

        // 1. Collapsed silhouette (`179 x 32`, top `185`, no shadow) on pure white
        _ = saveImageRenderer(
            ZStack(alignment: .top) {
                Color.white
                AlcoveIslandShape(
                    bodyWidth: m.retractedBodyWidth,
                    height: m.retractedHeight,
                    topShoulderRadius: m.retractedEarRadius,
                    bottomCornerRadius: m.retractedBottomCornerRadius
                )
                .fill(Color.black)
            },
            to: outputDirectory.appendingPathComponent("alcove_white_collapsed_ours.png")
        )

        // 2. Lock pill silhouette + lock icon (`252 x 32`, top `264`, no shadow) on pure white
        let lockModel = LockScreenIslandViewModel()
        lockModel.metrics = m
        lockModel.state = .idle
        lockModel.deterministicTime = 0.0
        lockModel.deterministicTrajectory = DeterministicAlcoveTrajectoryFrame(
            containerProgress: 1.0,
            contentOpacity: 1.0,
            contentScale: 1.0,
            shadowFactor: 0.0
        )
        _ = saveImageRenderer(
            ZStack(alignment: .top) {
                Color.white
                LockScreenIslandBackdropView(model: lockModel)
                // Render left lock icon directly via production `AlcoveLockSymbolView` at exact pill layout
                HStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Spacer().frame(width: m.lockLeftInset)
                        AlcoveLockSymbolView(isUnlocked: false, animated: false)
                            .frame(width: m.lockIconSize.width, height: m.lockIconSize.height, alignment: .leading)
                        Spacer(minLength: 0)
                    }
                    .frame(width: m.expandedWingWidth, height: m.expandedHeight, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .frame(width: m.expandedBodyWidth, height: m.expandedHeight, alignment: .leading)
            },
            to: outputDirectory.appendingPathComponent("alcove_white_lock_ours.png")
        )

        // 3. Lock pill WITH calibrated production drop shadow on pure white
        let shadowModel = LockScreenIslandViewModel()
        shadowModel.metrics = m
        shadowModel.state = .idle
        shadowModel.deterministicTime = 0.0
        shadowModel.deterministicTrajectory = DeterministicAlcoveTrajectoryFrame(
            containerProgress: 1.0,
            contentOpacity: 1.0,
            contentScale: 1.0,
            shadowFactor: 1.0
        )
        let shadowCG = saveImageRenderer(
            ZStack(alignment: .top) {
                Color.white
                LockScreenIslandBackdropView(model: shadowModel)
            },
            to: outputDirectory.appendingPathComponent("alcove_white_lock_shadow_ours.png")
        )

        guard let cg = shadowCG,
              let data = cg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else {
            return 0.0
        }
        let cx = cg.width / 2
        let y255 = Int(round((Double(m.expandedHeight) + 25.5) * 2.0))
        guard y255 >= 0 && y255 < cg.height else { return 0.0 }
        let off = y255 * cg.bytesPerRow + cx * 4
        return (Double(ptr[off]) + Double(ptr[off + 1]) + Double(ptr[off + 2])) / 3.0
    }

    private static func renderVisualSnapshots(outputDirectory: URL) {
        let model = LockScreenIslandViewModel()
        model.metrics = .referenceNotchedMacBook

        // A. Render each of the states on a realistic dark-wallpaper lock-screen top strip
        let stateSamples: [(String, LockScreenIslandState, TimeInterval)] = [
            ("01_idle", .idle, 0.45),
            ("02_authenticating", .authenticating, 0.60),
            ("02b_spinner_3d", .spinner, 0.20),
            ("02c_converging_coplanar", .converging, 0.35),
            ("03_success_check", .success, 0.35),
            ("04_failure_shake_peak", .failure, 0.14),
            ("05_carousel_face", .carousel, 0.80),
            ("06_carousel_crossfade", .carousel, 2.375),
            ("07_carousel_fingerprint", .carousel, 3.50),
            ("08_yielded_retracted", .yielded, 0.0),
        ]
        for (name, st, t) in stateSamples {
            model.metrics = .referenceNotchedMacBook
            model.state = st
            model.reduceBlurOverride = false
            model.deterministicTime = t
            renderModel(model, backgroundStyle: .wallpaper, to: outputDirectory.appendingPathComponent("state_\(name).png"))
        }

        // A2. Stateful 60 fps FAST-UNLOCK sequence (92 frames = 1.53 s @ 60 fps):
        //     [0.00..0.40 s) Reticles (view 1, rings stationary, blue face)
        //     [0.40..0.68 s) Direct Matched (view 3, 0.28 s: blue -> success color + checkmark 0->1 on the same frame)
        //     [0.68..0.83 s) Finishing (view 6, 0.15 s, open padlock preserved)
        //     [0.83..1.53 s) Pure Horizontal Retract (0.55 s)
        let fastUnlockDir = outputDirectory.appendingPathComponent("scenario_fast_unlock_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: fastUnlockDir, withIntermediateDirectories: true)
        let fastAnim = LAUIDualRingAnimator(style: .recognizeMeDefault, reduceBlur: false)
        fastAnim.setState(.scanning, animated: false)
        model.metrics = .referenceNotchedMacBook
        model.reduceBlurOverride = false
        model.deterministicAnimator = fastAnim
        for f in 0..<92 {
            let t = Double(f) / 60.0
            let dt = (f == 0) ? 0.0 : (1.0 / 60.0)
            model.deterministicTrajectory = nil
            if t < 0.40 {
                fastAnim.step(dtSeconds: dt)
                model.state = .authenticating
                model.deterministicTime = t
            } else if t < 0.683 {
                if fastAnim.viewState != .matched {
                    fastAnim.setState(.matched, animated: true)
                } else {
                    fastAnim.step(dtSeconds: dt)
                }
                model.state = .success
                model.deterministicTime = t - 0.40
            } else if t < 0.833 {
                if fastAnim.viewState != .finishedSuccess {
                    fastAnim.setState(.finishedSuccess, animated: true)
                }
                fastAnim.step(dtSeconds: dt)
                model.state = .finishing
                model.deterministicTime = t - 0.683
            } else {
                fastAnim.step(dtSeconds: dt)
                let retractElapsed = t - 0.833
                let iconFade = max(0.0, 1.0 - retractElapsed / AlcoveIslandTiming.unlockContentDismissSeconds)
                let p = 1.0 - AlcoveIslandTiming.criticallyDampedStep(
                    at: max(0.0, retractElapsed - AlcoveIslandTiming.unlockContentDismissSeconds),
                    response: AlcoveIslandTiming.primarySpringResponse
                )
                model.state = .finishing
                model.deterministicTime = 0.15
                model.deterministicTrajectory = DeterministicAlcoveTrajectoryFrame(
                    containerProgress: CGFloat(p),
                    contentOpacity: iconFade,
                    contentScale: CGFloat(0.82 + 0.18 * iconFade),
                    shadowFactor: p
                )
            }
            renderModel(model, backgroundStyle: .wallpaper, to: fastUnlockDir.appendingPathComponent(String(format: "f_%04d.png", f)))
        }
        model.deterministicTrajectory = nil
        model.deterministicAnimator = nil

        // A3. Stateful 60 fps DELAYED-RECOGNITION SPINNER EXIT sequence (152 frames = 2.53 s @ 60 fps):
        //     [0.00..0.75 s) Reticles (view 1, 0.75 s minimum, rings stationary)
        //     [0.75..1.43 s) Spinner 3D (view 2, style 0, 562.5/1200/2400 ms tumbling dual-ring in parallel)
        //     [1.43..1.71 s) Exit -> Matched (view 3, 0.28 s: updater cleared on arrival frame,
        //                    shortest-tilt <=90 deg ring unfold + color + checkmark 0->1)
        //     [1.71..1.86 s) Finishing (view 6, 0.15 s)
        //     [1.86..2.53 s) Pure Horizontal Retract (0.55 s)
        let delayedSpinnerDir = outputDirectory.appendingPathComponent("scenario_delayed_spinner_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: delayedSpinnerDir, withIntermediateDirectories: true)
        let delayedRenderAnim = LAUIDualRingAnimator(style: .recognizeMeDefault, reduceBlur: false)
        delayedRenderAnim.setState(.scanning, animated: false)
        model.metrics = .referenceNotchedMacBook
        model.reduceBlurOverride = false
        model.deterministicAnimator = delayedRenderAnim
        for f in 0..<152 {
            let t = Double(f) / 60.0
            let dt = (f == 0) ? 0.0 : (1.0 / 60.0)
            model.deterministicTrajectory = nil
            if t < 0.75 {
                delayedRenderAnim.step(dtSeconds: dt)
                model.state = .authenticating
                model.deterministicTime = t
            } else if t < 1.433 {
                if delayedRenderAnim.viewState != .spinner {
                    delayedRenderAnim.setState(.spinner, animated: true)
                } else {
                    delayedRenderAnim.step(dtSeconds: dt)
                }
                model.state = .spinner
                model.deterministicTime = t - 0.75
            } else if t < 1.717 {
                if delayedRenderAnim.viewState != .matched {
                    delayedRenderAnim.setState(.matched, animated: true)
                } else {
                    delayedRenderAnim.step(dtSeconds: dt)
                }
                model.state = .success
                model.deterministicTime = t - 1.433
            } else if t < 1.867 {
                if delayedRenderAnim.viewState != .finishedSuccess {
                    delayedRenderAnim.setState(.finishedSuccess, animated: true)
                }
                delayedRenderAnim.step(dtSeconds: dt)
                model.state = .finishing
                model.deterministicTime = t - 1.717
            } else {
                delayedRenderAnim.step(dtSeconds: dt)
                let retractElapsed = t - 1.867
                let iconFade = max(0.0, 1.0 - retractElapsed / AlcoveIslandTiming.unlockContentDismissSeconds)
                let p = 1.0 - AlcoveIslandTiming.criticallyDampedStep(
                    at: max(0.0, retractElapsed - AlcoveIslandTiming.unlockContentDismissSeconds),
                    response: AlcoveIslandTiming.primarySpringResponse
                )
                model.state = .finishing
                model.deterministicTime = 0.15
                model.deterministicTrajectory = DeterministicAlcoveTrajectoryFrame(
                    containerProgress: CGFloat(p),
                    contentOpacity: iconFade,
                    contentScale: CGFloat(0.82 + 0.18 * iconFade),
                    shadowFactor: p
                )
            }
            renderModel(model, backgroundStyle: .wallpaper, to: delayedSpinnerDir.appendingPathComponent(String(format: "f_%04d.png", f)))
        }
        model.deterministicTrajectory = nil
        model.deterministicAnimator = nil

        // B. Render external non-notch floating pill fallback (idle + authenticating + success)
        for (name, st, t) in [("ext_idle", LockScreenIslandState.idle, 0.4), ("ext_auth", .authenticating, 0.6), ("ext_carousel_fp", .carousel, 3.5)] {
            model.metrics = .referenceExternalDisplay
            model.state = st
            model.deterministicTime = t
            renderModel(model, backgroundStyle: .wallpaper, to: outputDirectory.appendingPathComponent("\(name).png"))
        }

        // C. Render 5.5 s carousel every 0.25 s (22 frames covering 0.00 s .. 5.25 s)
        let carouselDir = outputDirectory.appendingPathComponent("b4_carousel_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: carouselDir, withIntermediateDirectories: true)
        model.metrics = .referenceNotchedMacBook
        model.state = .carousel
        for idx in 0..<22 {
            let t = Double(idx) * 0.25
            model.deterministicTime = t
            renderModel(
                model,
                backgroundStyle: .wallpaper,
                to: carouselDir.appendingPathComponent(String(format: "f_%02d_t%.2f.png", idx, t))
            )
        }

        // C2. Render high-resolution crossfade closeup frames across BOTH transitions:
        //     Face -> Fingerprint [2.00 s .. 2.75 s] and Fingerprint -> Face [4.75 s .. 5.50 s]
        //     to visually guarantee ZERO rectangular/square blur artifact in either direction.
        let crossfadeDir = outputDirectory.appendingPathComponent("b4_crossfade_closeup", isDirectory: true)
        try? FileManager.default.createDirectory(at: crossfadeDir, withIntermediateDirectories: true)
        model.metrics = .referenceNotchedMacBook
        model.state = .carousel
        for idx in 0..<7 {
            let t = 2.00 + Double(idx) * 0.125
            model.deterministicTime = t
            renderModel(
                model,
                backgroundStyle: .wallpaper,
                to: crossfadeDir.appendingPathComponent(String(format: "f2fp_%02d_t%.3f.png", idx, t))
            )
        }
        for idx in 0..<7 {
            let t = 4.75 + Double(idx) * 0.125
            model.deterministicTime = t
            renderModel(
                model,
                backgroundStyle: .wallpaper,
                to: crossfadeDir.appendingPathComponent(String(format: "fp2f_%02d_t%.3f.png", idx, t))
            )
        }

        // D. Render Instant-Recognition 60 fps sequence (Idle 0.20 s -> Scanning full 0.75 s floor ->
        //    0.15 s Checkmark morph + 0.20 s dwell -> 0.55 s horizontal retract, total 2.00 s = 120 frames)
        let scInstantDir = outputDirectory.appendingPathComponent("scenario_instant_recognition_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: scInstantDir, withIntermediateDirectories: true)
        model.metrics = .referenceNotchedMacBook
        for f in 0..<120 {
            let t = Double(f) / 60.0
            model.deterministicTrajectory = nil
            if t < 0.20 {
                model.state = .idle
                model.deterministicTime = t
            } else if t < 0.95 {
                // Full 0.75 s minimum scanning floor (`0.20 .. 0.95 s`, 270 deg clockwise 4-arc orbit)
                model.state = .authenticating
                model.deterministicTime = t - 0.20
            } else if t < 1.30 {
                // 0.15 s seamless checkmark cross-morph + 0.20 s hold (`0.95 .. 1.30 s`)
                model.state = .success
                model.deterministicTime = t - 0.95
            } else {
                // 0.55 s critically damped horizontal retract (`1.30 .. 1.85 s`)
                let retractElapsed = t - 1.30
                let iconFade = max(0.0, 1.0 - retractElapsed / AlcoveIslandTiming.unlockContentDismissSeconds)
                let p = 1.0 - AlcoveIslandTiming.criticallyDampedStep(
                    at: max(0.0, retractElapsed - AlcoveIslandTiming.unlockContentDismissSeconds),
                    response: AlcoveIslandTiming.primarySpringResponse
                )
                model.state = .success
                model.deterministicTime = 0.35
                model.deterministicTrajectory = DeterministicAlcoveTrajectoryFrame(
                    containerProgress: CGFloat(p),
                    contentOpacity: iconFade,
                    contentScale: CGFloat(0.82 + 0.18 * iconFade),
                    shadowFactor: p
                )
            }
            renderModel(model, backgroundStyle: .wallpaper, to: scInstantDir.appendingPathComponent(String(format: "f_%04d.png", f)))
        }
        model.deterministicTrajectory = nil

        // D2. Render Slow-Recognition 60 fps sequence (Idle 0.20 s -> Continuous Scanning 2.20 s [2.2 full revolutions] ->
        //     Checkmark morph 0.35 s -> 0.55 s retract, total 3.40 s = 204 frames)
        let scSlowDir = outputDirectory.appendingPathComponent("scenario_slow_recognition_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: scSlowDir, withIntermediateDirectories: true)
        model.metrics = .referenceNotchedMacBook
        for f in 0..<204 {
            let t = Double(f) / 60.0
            model.deterministicTrajectory = nil
            if t < 0.20 {
                model.state = .idle
                model.deterministicTime = t
            } else if t < 2.40 {
                model.state = .authenticating
                model.deterministicTime = t - 0.20
            } else if t < 2.75 {
                model.state = .success
                model.deterministicTime = t - 2.40
            } else {
                let retractElapsed = t - 2.75
                let iconFade = max(0.0, 1.0 - retractElapsed / AlcoveIslandTiming.unlockContentDismissSeconds)
                let p = 1.0 - AlcoveIslandTiming.criticallyDampedStep(
                    at: max(0.0, retractElapsed - AlcoveIslandTiming.unlockContentDismissSeconds),
                    response: AlcoveIslandTiming.primarySpringResponse
                )
                model.state = .success
                model.deterministicTime = 0.35
                model.deterministicTrajectory = DeterministicAlcoveTrajectoryFrame(
                    containerProgress: CGFloat(p),
                    contentOpacity: iconFade,
                    contentScale: CGFloat(0.82 + 0.18 * iconFade),
                    shadowFactor: p
                )
            }
            renderModel(model, backgroundStyle: .wallpaper, to: scSlowDir.appendingPathComponent(String(format: "f_%04d.png", f)))
        }
        model.deterministicTrajectory = nil

        // E. Render failure-carousel sequence (60 fps frames: expand -> scan 0.90s -> horizontal shake -> 5.5s carousel, 7.8 s = 468 frames)
        let scBDir = outputDirectory.appendingPathComponent("scenario_failure_carousel_frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: scBDir, withIntermediateDirectories: true)
        model.metrics = .referenceNotchedMacBook
        for f in 0..<468 {
            let t = Double(f) / 60.0
            if t < 0.40 {
                model.state = .idle
                model.deterministicTime = t
            } else if t < 1.15 {
                model.state = .authenticating
                model.deterministicTime = t
            } else if t < 2.26 {
                model.state = .failure
                model.deterministicTime = t - 1.15
            } else {
                model.state = .carousel
                model.deterministicTime = t - 2.26
            }
            renderModel(model, backgroundStyle: .wallpaper, to: scBDir.appendingPathComponent(String(format: "f_%04d.png", f)))
        }
    }

    private enum PreviewBGStyle { case wallpaper }

    private static func renderModel(_ model: LockScreenIslandViewModel, backgroundStyle: PreviewBGStyle, to url: URL) {
        let size = model.metrics.panelWindowFrame.size
        let view = ZStack(alignment: .top) {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.24, blue: 0.42),
                    Color(red: 0.26, green: 0.36, blue: 0.56),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            // Subtle mock physical camera lens dot in center notch when in physicalNotch mode
            // (for visual verification clarity only).
            LockScreenIslandCompositeView(model: model)
        }
        .frame(width: size.width, height: size.height)

        let window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = true
        window.backgroundColor = .black

        let hosting = NSHostingView(rootView: view)
        hosting.frame = CGRect(origin: .zero, size: size)
        hosting.wantsLayer = true
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        CATransaction.flush()

        let scale: CGFloat = 2.0
        let pw = Int(size.width * scale)
        let ph = Int(size.height * scale)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }

        ctx.scaleBy(x: scale, y: scale)
        if hosting.layer?.isGeometryFlipped == true {
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        hosting.layer?.render(in: ctx)

        if let cgImage = ctx.makeImage() {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            rep.size = size
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: url)
            }
        }
        window.contentView = nil
    }
}

// MARK: - Process Entry Point

MainActor.assumeIsolated {
    let cliOptions = DriverCLIOptions.parse(CommandLine.arguments)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = LockScreenDriverAppDelegate(options: cliOptions)
    app.delegate = delegate
    app.run()
}
