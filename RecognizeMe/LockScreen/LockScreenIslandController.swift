// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenIslandController.swift
//  RecognizeMe
//
//  Top-level decoupled presentation-layer controller for the Lock-Screen Notch Island.
//  Rebuilt to match Alcove 1.7.7 runtime presentation-layer choreography (Reports 66 & 67):
//    - Startup prewarming  : pre-builds LockPanel, SwiftUI hosts, SF Symbol lock hierarchy, `.ca` stage,
//                            and `unlock.caf` audio player during `start()` while hidden (alpha=0),
//                            eliminating the ~70 ms cold-start delay (cold/warm delta well within ±20 ms).
//    - Three-stage lock    : LockPanel instant at +60 ms (rest) / +25 ms (expanded) -> gap -> geometry +
//                            glyph mount on the exact same frame (+313 ms rest -> 253x32 via TSV keyframes;
//                            +298 ms expanded -> 253x32 single-driven `lock_expanded.tsv` keyframes).
//    - Three-stage unlock  : LockPanel instant off at +199 ms -> gap -> horizontal retract at +565 ms
//                            (253x32 -> 179x32 via TSV keyframes, settle 567 ms); `unlock.caf` fires on
//                            geometry start frame (TODO(calibrate)); direct parent stays 1.0 while 2nd
//                            ancestor fades out starting +25 ms after geo start (+590 ms -> 0.00);
//                            glyph layer removed (not faded) at settle + 266 ms.
//    - Wake while locked   : `presentAlreadyLockedForWake()` renders terminal `253x32` on frame 1 with
//                            zero entrance animation and zero rebuild.
//    - Interrupts          : Never cancels or resets in-flight transitions — position & velocity stay
//                            continuous across `interrupt_lock_expand` and `interrupt_unlock_lock`.
//    - Failure             : No failure animation branch on the pill container (keeps 253x32 steady;
//                            RecognizeMe's right-wing biometric Duo A5 shake & 5.5 s carousel run inside
//                            the right wing independently).
//

import AppKit
import Foundation
import QuartzCore
import SwiftUI

/// Configuration for `LockScreenIslandController`.
nonisolated struct LockScreenIslandConfiguration: Equatable, Sendable {
    /// CGS space absolute level (`401` in production, strictly above level-400 overlays; `0` supported for desktop diagnostics).
    var spaceAbsoluteLevel: Int32 = LockScreenSpaceManager.defaultAbsoluteLevel
    /// Owner tag in the on-disk space reclaim ledger.
    var spaceOwnerTag: String = "ryo.RecognizeMe.lockScreenIsland"
    /// Whether to attach panels to the CGS space (`true` for lockscreen; `false` allowed for pure desktop preview).
    var attachToCGSSpace: Bool = true
    /// Whether to automatically show/dismiss in response to `LockScreenSessionMonitor` lock/unlock events.
    var followSystemLockState: Bool = true
    /// Whether to keep the static `179x32` resting notch visible after unlock completes (false in RecognizeMe production
    /// so unlocked desktop has zero residual windows; true available for Alcove-style continuous probe testing).
    var keepRestingNotchVisible: Bool = false
    /// Mute audio output (for automated tests).
    var muteAudio: Bool? = nil
    /// Optional diagnostic badge shown on the island.
    var diagnosticBadgeText: String? = nil
    /// Whether illuminating Edge Light should temporarily boost display brightness to maximum and restore on extinguish.
    /// Enabled in RecognizeMe production (`LockScreenUnlockAgent`); disabled in automated test/preview harnesses.
    var manageEdgeLightDisplayBrightness: Bool = false
}

/// Helper target bridging `CADisplayLink` `@objc` selector callbacks into `@MainActor LockScreenIslandController`.
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: LockScreenIslandController?

    @objc func handleDisplayLinkTick(_ link: CADisplayLink) {
        guard let owner else {
            link.invalidate()
            return
        }
        owner.handleDisplayLinkTick()
    }
}

@MainActor
final class LockScreenIslandController {
    let configuration: LockScreenIslandConfiguration
    let spaceManager: LockScreenSpaceManager
    let panelController: LockScreenIslandPanelController
    let edgeLightController: LockScreenEdgeLightPanelController
    let sessionMonitor: LockScreenSessionMonitor
    let viewModel: LockScreenIslandViewModel
    let soundFeedback: LockScreenSoundFeedback
    let animationEngine: LockScreenAnimationEngine

    /// Monotonic counter used ONLY to cancel biometric right-wing lifecycle timers (spinner/shake/carousel/success dwell),
    /// NEVER to cancel or reset an in-flight container geometry transition (Report 66 §6 E1 interrupt continuity).
    private(set) var lifecycleGeneration: UInt64 = 0
    private var lifecycleTransitionTask: Task<Void, Never>?
    private var geometryWaitTask: Task<Void, Never>?
    private(set) var hasPendingSpinnerSchedule: Bool = false
    private var stateEnteredMediaTime: CFTimeInterval = CACurrentMediaTime()
    private var isStarted = false
    private var pendingHideTargetState: LockScreenIslandState = .hidden
    private var isUnlockChoreographyActive: Bool = false
    private var allowUnlockSoundOnCurrentDismiss: Bool = true

    // Frame-synchronized display-link driver (automatically stops when settled -> 0% CPU, zero micro-motion).
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    private var fallbackFrameTimer: Timer?
    private var lastShadowGeometryWidth: CGFloat = -1
    private var lastShadowGeometryHeight: CGFloat = -1

    private(set) var lastSpaceAudit: SpaceLifecycleAuditReport?
    private(set) var lastPanelDiagnostics: LockScreenPanelDiagnostics?
    private(set) var lastEvaluatedFrame: LockScreenAnimationFrame?
    private(set) var lastPresentationFailure: IslandPresentationFailure?
    /// Test-only failure injection hook for deterministic verification of geometry / CGS space / panel failure paths.
    var presentationFailureOverrideForTesting: IslandPresentationFailure? = nil

    /// Optional hook fired when system lock state changes (used by test drivers to run scripted scenarios).
    var onSystemLockStateChanged: ((LockScreenSessionSnapshot) -> Void)?
    /// Optional telemetry hook fired on every live animation tick (nil in production for zero overhead).
    var onFrameEvaluated: ((LockScreenAnimationFrame) -> Void)?

    var state: LockScreenIslandState {
        viewModel.state
    }

    var isVisibleOnLockScreen: Bool {
        panelController.isVisible && viewModel.state != .hidden
    }

    init(configuration: LockScreenIslandConfiguration = LockScreenIslandConfiguration()) {
        self.configuration = configuration
        self.spaceManager = LockScreenSpaceManager(
            absoluteLevel: configuration.spaceAbsoluteLevel,
            ownerTag: configuration.spaceOwnerTag
        )
        let resolvedMetrics = LockScreenIslandMetrics.resolve(for: nil)
        self.viewModel = LockScreenIslandViewModel()
        self.viewModel.metrics = resolvedMetrics
        self.viewModel.snapToCollapsed()
        self.viewModel.diagnosticBadgeText = configuration.diagnosticBadgeText
        self.panelController = LockScreenIslandPanelController(
            spaceManager: spaceManager,
            attachToCGSSpace: configuration.attachToCGSSpace,
            initialMetrics: resolvedMetrics
        )
        let brightnessController: LockScreenEdgeLightBrightnessController? =
            configuration.manageEdgeLightDisplayBrightness
            ? LockScreenEdgeLightBrightnessController(
                driver: SystemDisplayBrightnessDriver(),
                recoveryLedgerURL: LockScreenEdgeLightBrightnessController.defaultRecoveryLedgerURL()
            )
            : nil
        self.edgeLightController = LockScreenEdgeLightPanelController(
            spaceManager: spaceManager,
            attachToCGSSpace: configuration.attachToCGSSpace,
            initialMetrics: resolvedMetrics,
            brightnessController: brightnessController
        )
        self.sessionMonitor = LockScreenSessionMonitor(deferInitialQuery: !configuration.followSystemLockState)
        self.soundFeedback = LockScreenSoundFeedback(muted: configuration.muteAudio)
        self.animationEngine = LockScreenAnimationEngine()
        self.animationEngine.snapToRest(atMs: Self.nowMs())

        self.panelController.onScreenMetricsChanged = { [weak self] updatedMetrics in
            self?.viewModel.metrics = updatedMetrics
            self?.edgeLightController.updateMetrics(updatedMetrics)
        }
        self.sessionMonitor.onChange = { [weak self] snapshot in
            self?.handleSystemLockChange(snapshot)
        }
    }

    // MARK: - Lifecycle & Prewarming (Report 67 §12)

    func start() {
        guard !isStarted else { return }
        isStarted = true

        if configuration.attachToCGSSpace {
            lastSpaceAudit = spaceManager.prepareSpace()
        }
        edgeLightController.reclaimStaleBrightnessBoostIfNeeded()

        // Prewarm LockPanel, SwiftUI hosts, SF Symbol lock glyphs, `.ca` biometric stage, and `unlock.caf`
        // strictly offscreen (`alphaValue = 0`) so first lock eliminates the ~70 ms cold-start creation delay.
        prewarmSubsystems()

        if configuration.followSystemLockState {
            sessionMonitor.start()
            if sessionMonitor.snapshot.shouldPresentLockIsland {
                // Already locked at launch -> frame 1 is immediately terminal 253x32 (no entrance animation).
                presentAlreadyLockedForWake()
            }
        }
    }

    func stop() {
        cancelLifecycleOnly()
        geometryWaitTask?.cancel()
        geometryWaitTask = nil
        stopFrameClock()
        sessionMonitor.stop()
        isUnlockChoreographyActive = false
        animationEngine.snapToRest(atMs: Self.nowMs())
        viewModel.state = .hidden
        viewModel.snapToCollapsed()
        edgeLightController.shutdownAndRelease()
        panelController.shutdownAndRelease()
        isStarted = false
    }

    /// Re-validates the CGS lock-screen space, panel attachment, and notch metrics when this GUI session
    /// regains physical console ownership after Fast User Switching.
    func refreshForConsoleActivation() {
        guard isStarted else { return }
        if configuration.attachToCGSSpace {
            lastSpaceAudit = spaceManager.prepareSpace()
            panelController.reattachOffscreenPanelsToSpaceIfNeeded()
        }
        if let updated = LockScreenIslandMetrics.resolveValidated(for: nil) {
            viewModel.metrics = updated
            panelController.updateMetrics(updated)
            edgeLightController.updateMetrics(updated)
        }
    }

    /// Eagerly builds panels, warms SwiftUI + SF Symbol lock glyphs + `touch_ID_animation.ca`, and preloads audio
    /// while strictly invisible (`alphaValue = 0`, ordered out). Guarantees cold and warm lock timings match within ±20 ms.
    func prewarmSubsystems() {
        soundFeedback.preloadIfNeeded()
        BiometricGlyphStageNSView.prewarmAssets(
            glyphDiameter: viewModel.metrics.biometricGlyphSize,
            style: viewModel.glyphStyle
        )

        let metrics = LockScreenIslandMetrics.resolveValidated(for: nil) ?? viewModel.metrics
        viewModel.metrics = metrics

        // Warm-up pass 1: mount full lock-pill & glyph hierarchy offscreen (alpha=0) so SwiftUI & CoreAnimation
        // compile shape shaders, rasterize SF Symbol `lock.fill`, and initialize the `.ca` stage once at startup.
        viewModel.snapToLockPill()
        viewModel.state = .idle
        panelController.prewarm(
            metrics: metrics,
            backdrop: { [viewModel] in
                LockScreenIslandBackdropView(model: viewModel)
            },
            foreground: { [viewModel] in
                LockScreenIslandForegroundView(model: viewModel)
            }
        )

        // Warm-up pass 2: return cleanly to resting collapsed state (`179x32`, unmounted glyph) while staying hidden.
        viewModel.state = .hidden
        viewModel.snapToCollapsed()
        animationEngine.snapToRest(atMs: Self.nowMs())
        panelController.flushHiddenLayout()
        edgeLightController.prewarm(metrics: metrics)
    }

    // MARK: - Shared-Stack Edge Light Presentation (CGS Space 401, Level CGShieldingWindowLevel - 1)

    /// Shows or updates the self-drawn Edge Light overlay inside the Island's existing CGS space (level 401),
    /// strictly below the Island panels (`2147483627 < 2147483628 < 2147483629`).
    @discardableResult
    func presentEdgeLight(
        strength: Double,
        tint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint,
        animated: Bool = true
    ) -> LockScreenEdgeLightPanelDiagnostics? {
        let islandPrimaryWindowNumber = panelController.diagnostics()?.primaryWindowNumber
        return edgeLightController.show(
            metrics: viewModel.metrics,
            strength: strength,
            tint: tint,
            animated: animated,
            belowIslandWindowNumber: islandPrimaryWindowNumber
        )
    }

    /// Updates Edge Light intensity & tint while already illuminated.
    func updateEdgeLight(
        strength: Double,
        tint: Double = LockScreenEdgeLightSpec.defaultNormalizedTint
    ) {
        edgeLightController.updateIntensity(strength: strength, tint: tint)
    }

    /// Extinguishes Edge Light and detaches/orders out its panel cleanly without affecting the Island or space.
    func dismissEdgeLight(animated: Bool) {
        edgeLightController.hide(animated: animated)
    }

    // MARK: - Primary Lock / Wake / Unlock Choreography

    /// Presents the island for a new lock event using Alcove's exact 3-stage choreography:
    ///   LockPanel instant at +60 ms (or +25 ms from expanded) -> gap -> geometry + glyph mount at +313 ms (+298 ms).
    /// Never cancels an in-flight expand (velocity & position stay continuous).
    func presentForLockScreen() {
        beginLockChoreography(targetState: .idle, eventMediaTime: CACurrentMediaTime())
    }

    /// Awaits validated physical-notch geometry (`safeAreaInsets` + `auxiliaryTopLeftArea`/`RightArea`)
    /// before mounting any panel (first-frame discipline: zero placeholder frame, zero positioning drift).
    /// Anchors the 3-stage lock choreography to `eventMediaTime` and awaits the instantaneous LockPanel
    /// mount (+60 ms) so callers can verify fail-closed CGS space attachment immediately upon return.
    func presentForLockScreenAwaitingGeometry(
        targetState: LockScreenIslandState = .idle,
        maxWaitFrames: Int = 15,
        eventMediaTime: CFTimeInterval? = nil
    ) async -> Bool {
        lastPresentationFailure = nil
        if let injectedFailure = presentationFailureOverrideForTesting {
            lastPresentationFailure = injectedFailure
            return false
        }
        let lockEventTime = eventMediaTime ?? CACurrentMediaTime()
        let lockEventMs = lockEventTime * 1000.0
        geometryWaitTask?.cancel()
        geometryWaitTask = nil

        let finalMetrics: LockScreenIslandMetrics
        switch await awaitValidatedMetricsWithDiagnostics(maxWaitFrames: maxWaitFrames) {
        case .success(let resolved):
            finalMetrics = resolved
        case .failure(let error):
            lastPresentationFailure = error
            return false
        }

        beginLockChoreography(targetState: targetState, validatedMetrics: finalMetrics, eventMediaTime: lockEventTime)

        // Wait until the instantaneous LockPanel appearance offset (+60 ms from rest)
        // so `panelController.show(...)` mounts onto CGS space 401 and fail-closed verification succeeds.
        let targetRevealMs = lockEventMs + AlcoveLockTiming.lockFromRestPanelAppearMs
        let remainingMs = targetRevealMs - Self.nowMs()
        if remainingMs > 1.0 && !panelController.isVisible {
            try? await Task.sleep(for: .milliseconds(Int(ceil(remainingMs))))
            guard !Task.isCancelled else {
                lastPresentationFailure = IslandPresentationFailure(
                    category: .panel,
                    code: .panelPresentationCancelled,
                    detail: "stage=panel_reveal_wait"
                )
                return false
            }
        }
        stepAnimationClock(atMs: max(Self.nowMs(), targetRevealMs))
        guard isVisibleOnLockScreen else {
            if lastPresentationFailure == nil {
                lastPresentationFailure = panelController.lastFailure
                    ?? spaceManager.lastFailure
                    ?? IslandPresentationFailure(
                        category: .panel,
                        code: .panelNotVisibleAfterShow,
                        detail: "mode=lock state=\(viewModel.state.rawValue) panelVisible=\(panelController.isVisible)"
                    )
            }
            return false
        }
        lastPresentationFailure = nil
        return true
    }

    /// Wake while already locked (Report 67 §3): frame 1 is IMMEDIATELY terminal `253x32` with full opacity glyphs,
    /// zero entrance animation, and zero rebuild!
    func presentAlreadyLockedForWake() {
        presentAlreadyLockedForWake(targetState: .idle)
    }

    func presentAlreadyLockedForWake(targetState: LockScreenIslandState) {
        guard let resolved = LockScreenIslandMetrics.resolveValidated(for: nil) else {
            scheduleValidatedMetricsRetry { controller, ready in
                controller.commitAlreadyLockedTerminalFrame(metrics: ready, targetState: targetState)
            }
            return
        }
        commitAlreadyLockedTerminalFrame(metrics: resolved, targetState: targetState)
    }

    /// Async variant of `presentAlreadyLockedForWake()` awaiting validated physical-notch geometry on display wake.
    func presentAlreadyLockedForWakeAwaitingGeometry(
        targetState: LockScreenIslandState = .idle,
        maxWaitFrames: Int = 15
    ) async -> Bool {
        lastPresentationFailure = nil
        if let injectedFailure = presentationFailureOverrideForTesting {
            lastPresentationFailure = injectedFailure
            return false
        }
        geometryWaitTask?.cancel()
        geometryWaitTask = nil

        let finalMetrics: LockScreenIslandMetrics
        switch await awaitValidatedMetricsWithDiagnostics(maxWaitFrames: maxWaitFrames) {
        case .success(let resolved):
            finalMetrics = resolved
        case .failure(let error):
            lastPresentationFailure = error
            return false
        }
        commitAlreadyLockedTerminalFrame(metrics: finalMetrics, targetState: targetState)
        guard isVisibleOnLockScreen else {
            if lastPresentationFailure == nil {
                lastPresentationFailure = panelController.lastFailure
                    ?? spaceManager.lastFailure
                    ?? IslandPresentationFailure(
                        category: .panel,
                        code: .panelNotVisibleAfterShow,
                        detail: "mode=wake state=\(viewModel.state.rawValue) panelVisible=\(panelController.isVisible)"
                    )
            }
            return false
        }
        lastPresentationFailure = nil
        return true
    }

    private func awaitValidatedMetricsWithDiagnostics(
        maxWaitFrames: Int = 15
    ) async -> Result<LockScreenIslandMetrics, IslandPresentationFailure> {
        let initial = LockScreenIslandMetrics.resolveValidatedWithDiagnostics(for: nil)
        if case .success = initial {
            return initial
        }
        for _ in 0..<maxWaitFrames {
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled else {
                return .failure(IslandPresentationFailure(
                    category: .panel,
                    code: .panelPresentationCancelled,
                    detail: "stage=geometry_wait"
                ))
            }
            let retry = LockScreenIslandMetrics.resolveValidatedWithDiagnostics(for: nil)
            if case .success = retry {
                return retry
            }
        }
        return LockScreenIslandMetrics.resolveValidatedWithDiagnostics(for: nil, allowCachedNotchFallback: true)
    }

    private func awaitValidatedMetrics(maxWaitFrames: Int = 15) async -> LockScreenIslandMetrics? {
        try? await awaitValidatedMetricsWithDiagnostics(maxWaitFrames: maxWaitFrames).get()
    }

    private func scheduleValidatedMetricsRetry(
        _ onReady: @escaping @MainActor (LockScreenIslandController, LockScreenIslandMetrics) -> Void
    ) {
        geometryWaitTask?.cancel()
        geometryWaitTask = Task { @MainActor [weak self] in
            guard let self, let ready = await self.awaitValidatedMetrics() else { return }
            onReady(self, ready)
        }
    }

    private func commitAlreadyLockedTerminalFrame(
        metrics resolved: LockScreenIslandMetrics,
        targetState: LockScreenIslandState = .idle
    ) {
        isUnlockChoreographyActive = false
        viewModel.isUnlocking = false
        viewModel.metrics = resolved

        // If already visible and settled at 253x32 terminal state, do ZERO rebuild & ZERO re-animation!
        if panelController.isVisible,
           viewModel.lockPanelVisible,
           viewModel.glyphLayerMounted,
           viewModel.glyphDirectParentOpacity >= 0.999,
           viewModel.glyphSecondAncestorOpacity >= 0.999,
           abs(viewModel.liveBodyWidth - resolved.expandedBodyWidth) < 0.5,
           abs(viewModel.liveBodyHeight - resolved.expandedHeight) < 0.5,
           animationEngine.mode == .settled {
            if viewModel.state == .hidden || viewModel.state != targetState {
                setViewModelState(targetState)
            }
            return
        }

        stopFrameClock()
        let nowMs = Self.nowMs()
        animationEngine.snapToLockedRest(atMs: nowMs)
        let terminalFrame = animationEngine.evaluate(atMs: nowMs, metrics: resolved)
        viewModel.applyAnimationFrame(terminalFrame)
        lastEvaluatedFrame = terminalFrame
        if viewModel.state == .hidden || viewModel.state != targetState {
            setViewModelState(targetState)
        }

        guard ensurePanelsMounted(validatedMetrics: resolved) else {
            setViewModelState(.hidden)
            viewModel.snapToCollapsed()
            return
        }
    }

    /// Dismisses the island using Alcove's exact 3-stage unlock choreography:
    ///   LockPanel instant off at +199 ms -> gap -> horizontal retract at +565 ms (settle +567 ms, `unlock.caf`
    ///   on geo start frame [TODO(calibrate)]) -> 2nd ancestor fades out at +590 ms (direct parent stays 1.0) ->
    ///   glyph layer removed (not faded) at settle + 266 ms.
    /// NEVER cancels or resets an in-flight lock animation (Report 66 §6 E1 interrupt continuity).
    func dismissForUnlock() {
        dismissForUnlock(eventMediaTime: CACurrentMediaTime(), terminalState: .hidden, playSound: true)
    }

    func dismissForUnlock(
        eventMediaTime: CFTimeInterval,
        terminalState: LockScreenIslandState = .hidden,
        playSound: Bool = true
    ) {
        cancelLifecycleOnly()
        pendingHideTargetState = terminalState
        allowUnlockSoundOnCurrentDismiss = playSound

        // If unlock choreography is already smoothly running toward the same terminal state, avoid restarting it.
        if isUnlockChoreographyActive && animationEngine.mode != .settled {
            return
        }

        let hasPendingLock: Bool
        switch animationEngine.mode {
        case .horizontalLockUnlock:
            hasPendingLock = true
        case .settled:
            hasPendingLock = false
        }

        guard panelController.isVisible || viewModel.state != .hidden || hasPendingLock else {
            viewModel.state = terminalState
            viewModel.snapToCollapsed()
            return
        }

        viewModel.isUnlocking = true
        isUnlockChoreographyActive = true
        let eventMs = eventMediaTime * 1000.0
        animationEngine.triggerUnlock(atMs: eventMs)
        startFrameClockIfNeeded()
        stepAnimationClock(atMs: Self.nowMs())
    }

    /// Runs the full post-unlock presentation strictly AFTER macOS has unlocked and entered the desktop:
    /// opens the left padlock (`lock.open.fill`), draws the green checkmark if unlocked via Face ID (or keeps
    /// the calm glyph if unlocked via Touch ID / password), plays `unlock.caf` on the desktop, and retracts.
    func completeUnlockIntoDesktop(showFaceSuccess: Bool) {
        let now = CACurrentMediaTime()
        cancelLifecycleOnly()

        if showFaceSuccess {
            setViewModelState(.success)
        } else {
            switch viewModel.state {
            case .carousel, .failure:
                setViewModelState(.yielded)
            case .spinner, .authenticating, .converging:
                setViewModelState(.idle)
            default:
                break
            }
        }

        dismissForUnlock(eventMediaTime: now, terminalState: .hidden, playSound: true)

        if showFaceSuccess && isUnlockChoreographyActive {
            let gen = lifecycleGeneration
            let matchedMs = max(
                Int((LAUIGlyphStateMinimumDuration.defaultStateSeconds * 1000.0).rounded()),
                Int((BiometricGlyphStageNSView.checkmarkDrawDurationSeconds * 1000.0).rounded())
            )
            lifecycleTransitionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(matchedMs))
                guard !Task.isCancelled,
                      let self,
                      self.lifecycleGeneration == gen,
                      self.viewModel.state == .success else { return }
                self.setViewModelState(.finishing)
            }
        }
    }

    /// Immediately hides the island with zero unlock sound (used when disabling RecognizeMe in settings or uninstalling).
    func hideSilently() {
        cancelLifecycleOnly()
        geometryWaitTask?.cancel()
        geometryWaitTask = nil
        stopFrameClock()
        isUnlockChoreographyActive = false
        allowUnlockSoundOnCurrentDismiss = false
        animationEngine.snapToRest(atMs: Self.nowMs())
        viewModel.state = .hidden
        viewModel.snapToCollapsed()
        edgeLightController.hideImmediately()
        panelController.hideImmediately()
    }

    // MARK: - Biometric State Transitions (Content Layout & Right-Wing Glyphs Preserved)

    private func setViewModelState(_ newState: LockScreenIslandState) {
        if viewModel.state != newState {
            viewModel.state = newState
            stateEnteredMediaTime = CACurrentMediaTime()
        }
    }

    func transition(to newState: LockScreenIslandState) {
        switch newState {
        case .hidden:
            dismissForUnlock()

        case .idle:
            if isActiveLockPresentedOrScheduled {
                cancelLifecycleOnly()
                setViewModelState(.idle)
            } else {
                beginLockChoreography(targetState: .idle, eventMediaTime: CACurrentMediaTime())
            }

        case .authenticating:
            if isActiveLockPresentedOrScheduled {
                cancelLifecycleOnly()
                setViewModelState(.authenticating)
            } else {
                beginLockChoreography(targetState: .authenticating, eventMediaTime: CACurrentMediaTime())
            }

        case .spinner:
            if isActiveLockPresentedOrScheduled {
                cancelLifecycleOnly()
                setViewModelState(.spinner)
            } else {
                beginLockChoreography(targetState: .spinner, eventMediaTime: CACurrentMediaTime())
            }

        case .converging:
            if isActiveLockPresentedOrScheduled {
                cancelLifecycleOnly()
                setViewModelState(.converging)
            } else {
                beginLockChoreography(targetState: .converging, eventMediaTime: CACurrentMediaTime())
            }

        case .success:
            triggerSuccess(autoRetractAfter: AlcoveIslandTiming.defaultSuccessMarkDwellSeconds)

        case .failure:
            triggerFailure(autoEnterCarousel: true)

        case .carousel:
            if isActiveLockPresentedOrScheduled {
                cancelLifecycleOnly()
                setViewModelState(.carousel)
            } else {
                beginLockChoreography(targetState: .carousel, eventMediaTime: CACurrentMediaTime())
            }

        case .finishing:
            if isActiveLockPresentedOrScheduled {
                cancelLifecycleOnly()
                setViewModelState(.finishing)
            } else {
                beginLockChoreography(targetState: .finishing, eventMediaTime: CACurrentMediaTime())
            }

        case .yielded:
            yieldToPasscode()
        }
    }

    private var isActiveLockPresentedOrScheduled: Bool {
        if isUnlockChoreographyActive { return false }
        if panelController.isVisible && viewModel.state != .hidden {
            return true
        }
        switch animationEngine.mode {
        case .horizontalLockUnlock(_, let lStart, let uStart):
            return lStart != nil && uStart == nil
        case .settled:
            return false
        }
    }

    /// Triggers RecognizeMe's right-wing Duo A5 horizontal failure shake and optional 5.5 s biometric carousel
    /// (or terminal fingerprint-only transition once max failed attempts is reached).
    /// Note (2026-12-02 brief): Alcove's lock-screen pill container has NO failure branch — the pill stays
    /// strictly steady at `253x32` with zero geometry disturbance.
    func triggerFailure(autoEnterCarousel: Bool = true) {
        triggerFailure(autoEnterCarousel: autoEnterCarousel, terminalFingerprintOnly: false)
    }

    func triggerFailure(autoEnterCarousel: Bool = true, terminalFingerprintOnly: Bool) {
        cancelLifecycleOnly()
        ensureMountedAtLockPillIfNeeded(.failure)
        let gen = lifecycleGeneration
        commitFailureNow(
            autoEnterCarousel: autoEnterCarousel,
            terminalFingerprintOnly: terminalFingerprintOnly,
            generation: gen
        )
    }

    private func commitFailureNow(
        autoEnterCarousel: Bool,
        terminalFingerprintOnly: Bool,
        generation gen: UInt64
    ) {
        setViewModelState(.failure)
        viewModel.shakeNonce &+= 1
        soundFeedback.playFailureSound()

        if terminalFingerprintOnly || autoEnterCarousel {
            let nextState: LockScreenIslandState = terminalFingerprintOnly ? .yielded : .carousel
            let shakeDuration = max(
                LAUIGlyphStateMinimumDuration.state5Seconds,
                LAUIShakeParameters.springBeginTime + LAUIShakeAnimationBuilder.analyticalSettlingDuration()
            )
            let shakeWaitMs = Int((shakeDuration * 1000.0).rounded())
            lifecycleTransitionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(shakeWaitMs))
                guard !Task.isCancelled,
                      let self,
                      self.lifecycleGeneration == gen,
                      self.viewModel.state == .failure else { return }
                self.setViewModelState(nextState)
            }
        } else {
            let idleReturnMs = Int((LAUIGlyphStateMinimumDuration.state5Seconds * 1000.0).rounded())
            lifecycleTransitionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(idleReturnMs))
                guard !Task.isCancelled,
                      let self,
                      self.lifecycleGeneration == gen,
                      self.viewModel.state == .failure else { return }
                self.setViewModelState(.idle)
            }
        }
    }

    /// Schedules a generation-guarded transition into `.spinner` ONLY if authentication is still waiting past `delay`.
    func scheduleSpinnerIfStillWaiting(after delay: TimeInterval) {
        cancelLifecycleOnly()
        let gen = lifecycleGeneration
        let waitMs = max(1, Int((delay * 1000.0).rounded()))
        hasPendingSpinnerSchedule = true
        lifecycleTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(waitMs))
            guard !Task.isCancelled,
                  let self,
                  self.lifecycleGeneration == gen,
                  self.viewModel.state == .authenticating else {
                self?.hasPendingSpinnerSchedule = false
                return
            }
            self.hasPendingSpinnerSchedule = false
            self.setViewModelState(.spinner)
        }
    }

    /// Triggers single-transition biometric success (green checkmark + `lock.open.fill`), then enters
    /// the 3-stage unlock choreography cleanly (`unlock.caf` fires once on unlock geometry start frame).
    func triggerSuccess(autoRetractAfter delay: TimeInterval = LAUIGlyphStateMinimumDuration.defaultStateSeconds) {
        cancelLifecycleOnly()
        ensureMountedAtLockPillIfNeeded(.success)
        let gen = lifecycleGeneration
        commitSuccessNow(autoRetractAfter: delay, generation: gen)
    }

    private func commitSuccessNow(autoRetractAfter delay: TimeInterval, generation gen: UInt64) {
        setViewModelState(.success)

        guard delay > 0 else { return }
        let matchedMs = max(
            Int((LAUIGlyphStateMinimumDuration.defaultStateSeconds * 1000.0).rounded()),
            Int((BiometricGlyphStageNSView.checkmarkDrawDurationSeconds * 1000.0).rounded())
        )
        let finishMs = max(16, Int((LAUIGlyphStateMinimumDuration.defaultStateSeconds * 1000.0).rounded()))
        lifecycleTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(matchedMs))
            guard !Task.isCancelled,
                  let self,
                  self.lifecycleGeneration == gen,
                  self.viewModel.state == .success else { return }
            self.setViewModelState(.finishing)

            try? await Task.sleep(for: .milliseconds(finishMs))
            guard !Task.isCancelled,
                  self.lifecycleGeneration == gen,
                  self.viewModel.state == .finishing else { return }
            self.dismissForUnlock(eventMediaTime: CACurrentMediaTime(), terminalState: .hidden)
        }
    }

    func yieldToPasscode() {
        cancelLifecycleOnly()
        viewModel.isUnlocking = false
        if isActiveLockPresentedOrScheduled {
            setViewModelState(.yielded)
        } else {
            beginLockChoreography(targetState: .yielded, eventMediaTime: CACurrentMediaTime())
        }
    }

    // MARK: - Internal Lock Choreography & Display-Link Tick Engine

    private func beginLockChoreography(
        targetState: LockScreenIslandState,
        validatedMetrics: LockScreenIslandMetrics? = nil,
        eventMediaTime: CFTimeInterval
    ) {
        isUnlockChoreographyActive = false
        viewModel.isUnlocking = false
        soundFeedback.preloadIfNeeded()

        guard let resolved = validatedMetrics ?? LockScreenIslandMetrics.resolveValidated(for: nil) else {
            // First-frame discipline: NEVER mount a drifting placeholder frame. Defer until validated.
            scheduleValidatedMetricsRetry { controller, ready in
                controller.beginLockChoreography(
                    targetState: targetState,
                    validatedMetrics: ready,
                    eventMediaTime: eventMediaTime
                )
            }
            return
        }

        viewModel.metrics = resolved
        setViewModelState(targetState)

        let eventMs = eventMediaTime * 1000.0
        animationEngine.triggerLock(atMs: eventMs)
        startFrameClockIfNeeded()
        stepAnimationClock(atMs: Self.nowMs())
    }

    private func ensureMountedAtLockPillIfNeeded(_ activeState: LockScreenIslandState) {
        isUnlockChoreographyActive = false
        viewModel.isUnlocking = false
        if !panelController.isVisible {
            guard let resolved = LockScreenIslandMetrics.resolveValidated(for: nil) else { return }
            viewModel.metrics = resolved
            let nowMs = Self.nowMs()
            animationEngine.snapToLockedRest(atMs: nowMs)
            let frame = animationEngine.evaluate(atMs: nowMs, metrics: resolved)
            viewModel.applyAnimationFrame(frame)
            lastEvaluatedFrame = frame
            _ = ensurePanelsMounted(validatedMetrics: resolved)
        }
        setViewModelState(activeState)
    }

    @discardableResult
    private func ensurePanelsMounted(
        validatedMetrics: LockScreenIslandMetrics? = nil
    ) -> Bool {
        let resolved: LockScreenIslandMetrics
        if let validatedMetrics {
            resolved = validatedMetrics
        } else {
            switch LockScreenIslandMetrics.resolveValidatedWithDiagnostics(for: nil) {
            case .success(let metrics):
                resolved = metrics
            case .failure(let error):
                lastPresentationFailure = error
                return false
            }
        }
        if !panelController.isVisible {
            if configuration.attachToCGSSpace && spaceManager.activeSpaceID == nil {
                lastSpaceAudit = spaceManager.prepareSpace()
                if spaceManager.activeSpaceID == nil {
                    lastPresentationFailure = spaceManager.lastFailure ?? IslandPresentationFailure(
                        category: .cgsSpace,
                        code: .cgsSpaceCreateFailed,
                        detail: "level=\(spaceManager.absoluteLevel)"
                    )
                    return false
                }
            }
            viewModel.metrics = resolved
            let diag = panelController.show(
                metrics: resolved,
                backdrop: { [viewModel] in
                    LockScreenIslandBackdropView(model: viewModel)
                },
                foreground: { [viewModel] in
                    LockScreenIslandForegroundView(model: viewModel)
                }
            )
            lastPanelDiagnostics = diag
            if diag == nil {
                lastPresentationFailure = panelController.lastFailure ?? spaceManager.lastFailure ?? IslandPresentationFailure(
                    category: .panel,
                    code: .panelNotVisibleAfterShow,
                    detail: "attachToCGSSpace=\(configuration.attachToCGSSpace)"
                )
                return false
            }
        }
        lastPresentationFailure = nil
        return true
    }

    private func startFrameClockIfNeeded() {
        guard displayLink == nil && fallbackFrameTimer == nil else { return }

        if let screen = LockScreenIslandMetrics.preferredTargetScreen() {
            let proxy = DisplayLinkProxy()
            proxy.owner = self
            let link = screen.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleDisplayLinkTick(_:)))
            link.add(to: .main, forMode: .common)
            self.displayLinkProxy = proxy
            self.displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDisplayLinkTick()
                }
            }
            timer.tolerance = 0.001
            RunLoop.main.add(timer, forMode: .common)
            self.fallbackFrameTimer = timer
        }
    }

    private func stopFrameClock() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
        fallbackFrameTimer?.invalidate()
        fallbackFrameTimer = nil
    }

    fileprivate func handleDisplayLinkTick() {
        stepAnimationClock(atMs: Self.nowMs())
    }

    /// Evaluates one frame of `animationEngine` and commits panel visibility, geometry, WindowServer shadow
    /// invalidation, glyph ancestor opacities, provisional `unlock.caf`, and post-unlock teardown cleanly.
    func stepAnimationClock(atMs nowMs: Double) {
        let metrics = viewModel.metrics
        let frame = animationEngine.evaluate(atMs: nowMs, metrics: metrics)
        lastEvaluatedFrame = frame

        // Apply frame values before any panel reveal so frame 1 renders exact coordinates & opacities.
        viewModel.applyAnimationFrame(frame)

        // Instantaneous LockPanel mount (+60 ms from rest):
        if frame.lockPanelVisible && !panelController.isVisible {
            _ = ensurePanelsMounted(validatedMetrics: metrics)
        }

        // Refresh WindowServer standard window shadow only on meaningful silhouette deltas
        // (>= 6 pt) or on the final settle frame, avoiding 60–120 Hz WindowServer shadow churn.
        if panelController.isVisible {
            let dw = abs(frame.bodyWidth - lastShadowGeometryWidth)
            let dh = abs(frame.bodyHeight - lastShadowGeometryHeight)
            let significantDelta = (dw > 6.0 || dh > 6.0)
            let finalSettleSnap = (!frame.isAnimating && (dw > 0.1 || dh > 0.1))
            if significantDelta || finalSettleSnap {
                lastShadowGeometryWidth = frame.bodyWidth
                lastShadowGeometryHeight = frame.bodyHeight
                panelController.invalidatePrimaryShadow()
            }
        }

        // One-shot provisional `unlock.caf` playback on unlock geometry start frame (+565 ms rel UNLOCK).
        // TODO(calibrate): relocate if CoreAudio tap measurement pins an earlier offset in [+199...+565 ms].
        if frame.shouldPlayUnlockSound && allowUnlockSoundOnCurrentDismiss {
            soundFeedback.playUnlockClick()
        }

        onFrameEvaluated?(frame)

        // Post-unlock completion (after settle + 266 ms glyph layer removal):
        if frame.didCompleteUnlockSequence {
            isUnlockChoreographyActive = false
            viewModel.isUnlocking = false
            setViewModelState(pendingHideTargetState)
            if !configuration.keepRestingNotchVisible {
                panelController.hideImmediately()
            }
        }

        // Stop display link completely once settled -> 0% CPU and strictly zero micro-motion at rest / lock-rest.
        if !frame.isAnimating {
            stopFrameClock()
        }
    }

    private func cancelLifecycleOnly() {
        lifecycleGeneration &+= 1
        lifecycleTransitionTask?.cancel()
        lifecycleTransitionTask = nil
        hasPendingSpinnerSchedule = false
    }

    private func handleSystemLockChange(_ snapshot: LockScreenSessionSnapshot) {
        onSystemLockStateChanged?(snapshot)
        guard configuration.followSystemLockState else { return }
        if snapshot.shouldPresentLockIsland {
            presentForLockScreen()
        } else {
            dismissForUnlock()
        }
    }

    private static func nowMs() -> Double {
        CACurrentMediaTime() * 1000.0
    }
}
