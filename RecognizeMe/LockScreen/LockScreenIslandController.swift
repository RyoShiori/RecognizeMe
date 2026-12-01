//
//  LockScreenIslandController.swift
//  RecognizeMe
//
//  Top-level decoupled presentation-layer controller for the Lock-Screen Notch Island.
//  Manages island expansion/retraction choreography and generation-based transition cancellation:
//    - Lock-in expand : mounts collapsed (`179 x 32`, top `185`), then expands purely horizontally
//      to lock pill (`252 x 32`, top `264`, height constant `32`) over `~0.55 s` critically damped
//      (`.spring(response: 0.35, dampingFraction: 1.0)`). Left lock + right biometric icons begin
//      independent fade/scale-in at ~90% width (`220 ms`) and settle in `~0.30 s`.
//    - Success retract: briefly presents open padlock + green checkmark, dismisses icons in `1–2 frames`
//      (`~33 ms`), then retracts purely horizontally (`264 -> 185`, constant `32 pt` height) over `~0.55 s`
//      before hiding panels cleanly.
//    - Inter-state morph: continuous container morph (`0.28 s`), gap (`0.13 s`), content entry (`0.30 s`).
//    - Cancellation   : monotonic `transitionGeneration` counter invalidates all older tasks immediately
//      with zero queuing.
//    - Failure feedback: silent horizontal failure shake (`~1.11 s`) and `5.50 s` biometric carousel.
//

import AppKit
import Foundation
import QuartzCore
import SwiftUI

/// Public presentation-layer contract for downstream pipeline & test-driver integration.
@MainActor
protocol LockScreenIslandPresenting: AnyObject {
    var state: LockScreenIslandState { get }
    var isVisibleOnLockScreen: Bool { get }

    func start()
    func stop()

    /// Presents the island for an active lock session (expands horizontally from collapsed notch to lock pill).
    func presentForLockScreen()
    /// Dismisses the island cleanly when the screen unlocks (pure horizontal retract, zero residual windows).
    func dismissForUnlock()
    /// Direct state transition for test-driver or pipeline control.
    func transition(to newState: LockScreenIslandState)
    /// Triggers the silent failure shake immediately, optionally advancing into the biometric carousel.
    func triggerFailure(autoEnterCarousel: Bool)
    /// Triggers success immediately (checkmark + `unlock.caf` + 0.55 s pure horizontal retract).
    func triggerSuccess(autoRetractAfter delay: TimeInterval)
    /// Retracts island horizontally flush into notch so the user can enter their password unobstructed.
    func yieldToPasscode()
}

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
    /// Mute audio output (for automated tests).
    var muteAudio: Bool? = nil
    /// Optional diagnostic badge shown on the island.
    var diagnosticBadgeText: String? = nil
}

@MainActor
final class LockScreenIslandController: LockScreenIslandPresenting {
    let configuration: LockScreenIslandConfiguration
    let spaceManager: LockScreenSpaceManager
    let panelController: LockScreenIslandPanelController
    let sessionMonitor: LockScreenSessionMonitor
    let viewModel: LockScreenIslandViewModel
    let soundFeedback: LockScreenSoundFeedback

    /// Monotonic generation counter for immediate transition cancellation:
    /// every new container transition bumps `transitionGeneration` and cancels all pending tasks (zero queuing).
    private(set) var transitionGeneration: UInt64 = 0
    private var containerTransitionTask: Task<Void, Never>?
    private var contentTransitionTask: Task<Void, Never>?
    private var lifecycleTransitionTask: Task<Void, Never>?
    private(set) var hasPendingSpinnerSchedule: Bool = false
    private var stateEnteredMediaTime: CFTimeInterval = CACurrentMediaTime()
    private var isRetractingToHidden: Bool = false
    private var isStarted = false

    private(set) var lastSpaceAudit: SpaceLifecycleAuditReport?
    private(set) var lastPanelDiagnostics: LockScreenPanelDiagnostics?

    /// Optional hook fired when system lock state changes (used by test drivers to run scripted scenarios).
    var onSystemLockStateChanged: ((LockScreenSessionSnapshot) -> Void)?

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
        self.viewModel.diagnosticBadgeText = configuration.diagnosticBadgeText
        self.panelController = LockScreenIslandPanelController(
            spaceManager: spaceManager,
            attachToCGSSpace: configuration.attachToCGSSpace,
            initialMetrics: resolvedMetrics
        )
        self.sessionMonitor = LockScreenSessionMonitor(deferInitialQuery: !configuration.followSystemLockState)
        self.soundFeedback = LockScreenSoundFeedback(muted: configuration.muteAudio)

        self.panelController.onScreenMetricsChanged = { [weak self] updatedMetrics in
            self?.viewModel.metrics = updatedMetrics
        }
        self.sessionMonitor.onChange = { [weak self] snapshot in
            self?.handleSystemLockChange(snapshot)
        }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        if configuration.attachToCGSSpace {
            lastSpaceAudit = spaceManager.prepareSpace()
        }
        if configuration.followSystemLockState {
            sessionMonitor.start()
            if sessionMonitor.snapshot.shouldPresentLockIsland {
                presentForLockScreen()
            }
        }
    }

    func stop() {
        invalidateAllTransitions()
        sessionMonitor.stop()
        viewModel.state = .hidden
        viewModel.snapToCollapsed()
        panelController.shutdownAndRelease()
        isStarted = false
    }

    func presentForLockScreen() {
        beginExpandToLockPill(targetState: .idle)
    }

    /// Awaits validated physical-notch geometry (`safeAreaInsets` + `auxiliaryTopLeftArea`/`RightArea`)
    /// before mounting the island panels. Never presents a placeholder frame first — if screen geometry
    /// is transiently unsettled on lock/wake, waits 1 frame (`16 ms`) per check (up to ~240 ms).
    func presentForLockScreenAwaitingGeometry(maxWaitFrames: Int = 15) async -> Bool {
        let gen = invalidateAllTransitions()
        isRetractingToHidden = false

        var validated = LockScreenIslandMetrics.resolveValidated(for: nil)
        var attempts = 0
        while validated == nil && attempts < maxWaitFrames {
            attempts += 1
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, self.transitionGeneration == gen else { return false }
            validated = LockScreenIslandMetrics.resolveValidated(for: nil)
        }
        guard let finalMetrics = validated else {
            return false
        }
        beginExpandToLockPill(targetState: .idle, validatedMetrics: finalMetrics, existingGeneration: gen)
        return isVisibleOnLockScreen
    }

    func dismissForUnlock() {
        // If a horizontal retract toward `.hidden` is already smoothly in progress (e.g., started by
        // `triggerSuccess`), let it complete without stuttering; otherwise interrupt immediately.
        if isRetractingToHidden && panelController.isVisible {
            return
        }
        guard panelController.isVisible || viewModel.state != .hidden else {
            viewModel.state = .hidden
            viewModel.snapToCollapsed()
            return
        }
        let gen = invalidateAllTransitions()
        beginHorizontalRetract(targetState: .hidden, generation: gen)
    }

    /// Sets the active view-model state without imposing an artificial scanning dwell before unlock or failure transitions.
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
            if panelController.isVisible && !isRetractingToHidden && viewModel.containerMorphState == .lockPill {
                cancelLifecycleOnly()
                setViewModelState(.idle)
            } else {
                beginExpandToLockPill(targetState: .idle)
            }

        case .authenticating:
            // Preserve an in-flight lock-in expand & 90%-width content reveal if we just expanded
            // via `presentForLockScreen()`; otherwise start a clean horizontal expand.
            if panelController.isVisible && !isRetractingToHidden && (viewModel.containerMorphState == .lockPill || containerTransitionTask != nil) {
                cancelLifecycleOnly()
                setViewModelState(.authenticating)
            } else {
                beginExpandToLockPill(targetState: .authenticating)
            }

        case .spinner:
            if panelController.isVisible && !isRetractingToHidden && (viewModel.containerMorphState == .lockPill || containerTransitionTask != nil) {
                cancelLifecycleOnly()
                setViewModelState(.spinner)
            } else {
                beginExpandToLockPill(targetState: .spinner)
            }

        case .converging:
            if panelController.isVisible && !isRetractingToHidden && viewModel.containerMorphState == .lockPill {
                cancelLifecycleOnly()
                setViewModelState(.converging)
            } else {
                beginExpandToLockPill(targetState: .converging)
            }

        case .success:
            triggerSuccess(autoRetractAfter: AlcoveIslandTiming.defaultSuccessMarkDwellSeconds)

        case .failure:
            triggerFailure(autoEnterCarousel: true)

        case .carousel:
            if panelController.isVisible && !isRetractingToHidden && viewModel.containerMorphState == .lockPill {
                cancelLifecycleOnly()
                setViewModelState(.carousel)
            } else {
                beginExpandToLockPill(targetState: .carousel)
            }

        case .finishing:
            if panelController.isVisible && !isRetractingToHidden && viewModel.containerMorphState == .lockPill {
                cancelLifecycleOnly()
                setViewModelState(.finishing)
            } else {
                beginExpandToLockPill(targetState: .finishing)
            }

        case .yielded:
            yieldToPasscode()
        }
    }

    func triggerFailure(autoEnterCarousel: Bool = true) {
        cancelLifecycleOnly()
        ensureExpandedForActiveState(.failure)
        let gen = transitionGeneration
        commitFailureNow(autoEnterCarousel: autoEnterCarousel, generation: gen)
    }

    private func commitFailureNow(autoEnterCarousel: Bool, generation gen: UInt64) {
        setViewModelState(.failure)
        viewModel.shakeNonce &+= 1
        soundFeedback.playFailureSound()

        if autoEnterCarousel {
            // Horizontal shake duration (`~1.11 s >= 0.50 s`), followed by the biometric carousel.
            let shakeDuration = max(
                LAUIGlyphStateMinimumDuration.state5Seconds,
                LAUIShakeParameters.springBeginTime + LAUIShakeAnimationBuilder.analyticalSettlingDuration()
            )
            let shakeWaitMs = Int((shakeDuration * 1000.0).rounded())
            lifecycleTransitionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(shakeWaitMs))
                guard !Task.isCancelled,
                      let self,
                      self.transitionGeneration == gen,
                      self.viewModel.state == .failure else { return }
                self.setViewModelState(.carousel)
            }
        } else {
            // Failure falls back to idle (state 0) after `0.50 s`.
            let idleReturnMs = Int((LAUIGlyphStateMinimumDuration.state5Seconds * 1000.0).rounded())
            lifecycleTransitionTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(idleReturnMs))
                guard !Task.isCancelled,
                      let self,
                      self.transitionGeneration == gen,
                      self.viewModel.state == .failure else { return }
                self.setViewModelState(.idle)
            }
        }
    }

    /// Schedules a generation-guarded transition into `.spinner` (`view state 2`) ONLY if the
    /// authentication/processing session is still waiting after `delay` seconds (e.g., `0.75 s`
    /// Reticles state-1 minimum). Cancelled immediately on ANY outcome (`success`/`failure`/`yield`/`dismiss`),
    /// guaranteeing fast unlocks NEVER display a mandatory Spinner intro!
    func scheduleSpinnerIfStillWaiting(after delay: TimeInterval) {
        cancelLifecycleOnly()
        let gen = transitionGeneration
        let waitMs = max(1, Int((delay * 1000.0).rounded()))
        hasPendingSpinnerSchedule = true
        lifecycleTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(waitMs))
            guard !Task.isCancelled,
                  let self,
                  self.transitionGeneration == gen,
                  self.viewModel.state == .authenticating else {
                self?.hasPendingSpinnerSchedule = false
                return
            }
            self.hasPendingSpinnerSchedule = false
            self.setViewModelState(.spinner)
        }
    }

    func triggerSuccess(autoRetractAfter delay: TimeInterval = LAUIGlyphStateMinimumDuration.defaultStateSeconds) {
        let gen = invalidateAllTransitions()
        ensureExpandedForActiveState(.success)
        commitSuccessNow(autoRetractAfter: delay, generation: gen)
    }

    private func commitSuccessNow(autoRetractAfter delay: TimeInterval, generation gen: UInt64) {
        // Single-transition success (`view 3 -> t=5`): stops Spinner immediately (if active),
        // transitions color to `_successColor` + draws checkmark on the EXACT SAME FRAME + plays `unlock.caf`.
        setViewModelState(.success)
        viewModel.contentAnimation = LockScreenIslandViewModel.contentEntrySpring
        viewModel.contentVisible = true
        soundFeedback.playUnlockClick()

        guard delay > 0 else { return }
        // `.success` (`view 3`) runs for the `0.28 s` checkmark draw (`>= 0.15 s` minimum),
        // then `.finishing` (`view 6`) holds `0.15 s` before the `0.55 s` horizontal retract.
        let matchedMs = max(
            Int((LAUIGlyphStateMinimumDuration.defaultStateSeconds * 1000.0).rounded()),
            Int((BiometricGlyphStageNSView.checkmarkDrawDurationSeconds * 1000.0).rounded())
        )
        let finishMs = max(16, Int((LAUIGlyphStateMinimumDuration.defaultStateSeconds * 1000.0).rounded()))
        lifecycleTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(matchedMs))
            guard !Task.isCancelled,
                  let self,
                  self.transitionGeneration == gen,
                  self.viewModel.state == .success else { return }
            self.setViewModelState(.finishing)

            try? await Task.sleep(for: .milliseconds(finishMs))
            guard !Task.isCancelled,
                  self.transitionGeneration == gen,
                  self.viewModel.state == .finishing else { return }
            self.beginHorizontalRetract(targetState: .hidden, generation: gen)
        }
    }

    func yieldToPasscode() {
        guard panelController.isVisible || viewModel.state != .yielded else {
            viewModel.state = .yielded
            viewModel.snapToCollapsed()
            return
        }
        let gen = invalidateAllTransitions()
        beginHorizontalRetract(targetState: .yielded, generation: gen)
    }

    // MARK: - Transition Choreography Primitives

    /// Mounts panels in collapsed notch footprint (`179 x 32`, top `185`), then runs:
    /// 1) Pure horizontal expansion (`179 -> 252`, top `185 -> 264`, height constant `32`) with `0.35 / 1.0` spring (`~0.55 s`).
    /// 2) Independent icon fade/scale-in triggered when pill reaches ~90% width (`220 ms`), settling in `~0.30 s`.
    /// Never mounts with placeholder geometry: if `resolveValidated(for: nil)` returns `nil`, waits 1 frame (`16 ms`)
    /// up to 15 frames before presenting so frame 1 is guaranteed pixel-locked to the physical notch.
    private func beginExpandToLockPill(
        targetState: LockScreenIslandState,
        validatedMetrics: LockScreenIslandMetrics? = nil,
        existingGeneration: UInt64? = nil
    ) {
        let gen = existingGeneration ?? invalidateAllTransitions()
        isRetractingToHidden = false
        soundFeedback.preloadIfNeeded()

        guard let resolved = validatedMetrics ?? LockScreenIslandMetrics.resolveValidated(for: nil) else {
            // Geometry not yet settled on this tick — defer 1 frame rather than showing a placeholder frame.
            containerTransitionTask = Task { @MainActor [weak self] in
                for _ in 0..<15 {
                    try? await Task.sleep(for: .milliseconds(16))
                    guard !Task.isCancelled, let self, self.transitionGeneration == gen else { return }
                    if let ready = LockScreenIslandMetrics.resolveValidated(for: nil) {
                        self.beginExpandToLockPill(targetState: targetState, validatedMetrics: ready, existingGeneration: gen)
                        return
                    }
                }
            }
            return
        }

        let alreadyVisible = panelController.isVisible
        if !alreadyVisible {
            viewModel.containerAnimation = nil
            viewModel.contentAnimation = nil
            viewModel.snapToCollapsed()
        }
        viewModel.metrics = resolved
        setViewModelState(targetState)

        guard ensurePanelsMounted(validatedMetrics: resolved) else {
            setViewModelState(.hidden)
            viewModel.snapToCollapsed()
            return
        }

        // Trigger the 0.35/1.0 critically damped horizontal expand on the very next frame after the
        // collapsed notch silhouette commits at exact notch coordinates (`179 x 32`), guaranteeing
        // smooth horizontal expansion `185 -> 264` with zero cold-start snap or positioning drift.
        containerTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let self, self.transitionGeneration == gen else { return }
            self.viewModel.containerAnimation = LockScreenIslandViewModel.horizontalMorphSpring
            self.viewModel.containerMorphState = .lockPill
        }

        // Start left-lock + right-face independent fade/scale-in when pill reaches ~90% width (~220 ms),
        // settling in ~0.30 s (`contentEntrySpring`).
        let revealDelayMs = Int((AlcoveIslandTiming.contentRevealTriggerDelaySeconds * 1000.0).rounded()) + 16
        contentTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(revealDelayMs))
            guard !Task.isCancelled, let self, self.transitionGeneration == gen else { return }
            self.viewModel.contentAnimation = LockScreenIslandViewModel.contentEntrySpring
            self.viewModel.contentVisible = true
        }
    }

    /// Unlock / yield retract sequence:
    /// 1) Dismiss icons in 1–2 frames (`<= 33 ms`).
    /// 2) Pure horizontal collapse (`264 -> 185`, constant height `32 pt`) over `~0.55 s`.
    /// 3) Order panels out cleanly once retraction finishes (`580 ms`), generation-guarded.
    private func beginHorizontalRetract(targetState: LockScreenIslandState, generation gen: UInt64) {
        isRetractingToHidden = (targetState == .hidden)

        // Step 1: Fast 1–2 frame icon disappear (`~33 ms`).
        viewModel.contentAnimation = LockScreenIslandViewModel.contentDismissFast
        viewModel.contentVisible = false

        let iconDismissMs = Int((AlcoveIslandTiming.unlockContentDismissSeconds * 1000.0).rounded())
        let retractWaitMs = Int((AlcoveIslandTiming.panelHideAfterRetractSeconds * 1000.0).rounded())

        containerTransitionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(iconDismissMs))
            guard !Task.isCancelled, let self, self.transitionGeneration == gen else { return }

            // Step 2: Pure horizontal collapse (`0.35 / 1.0` critically damped, ~0.55 s monotonic).
            self.viewModel.containerAnimation = LockScreenIslandViewModel.horizontalMorphSpring
            self.viewModel.containerMorphState = .collapsed

            // Step 3: After monotonic retract settles, commit terminal state & hide panels cleanly.
            try? await Task.sleep(for: .milliseconds(retractWaitMs))
            guard !Task.isCancelled, self.transitionGeneration == gen else { return }
            self.isRetractingToHidden = false
            self.setViewModelState(targetState)
            self.panelController.hideImmediately()
        }
    }

    private func ensureExpandedForActiveState(_ activeState: LockScreenIslandState) {
        isRetractingToHidden = false
        guard ensurePanelsMounted() else { return }
        if viewModel.containerMorphState != .lockPill {
            viewModel.containerAnimation = LockScreenIslandViewModel.horizontalMorphSpring
            viewModel.containerMorphState = .lockPill
        }
        if !viewModel.contentVisible {
            viewModel.contentAnimation = LockScreenIslandViewModel.contentEntrySpring
            viewModel.contentVisible = true
        }
        setViewModelState(activeState)
    }

    @discardableResult
    private func ensurePanelsMounted(validatedMetrics: LockScreenIslandMetrics? = nil) -> Bool {
        if !panelController.isVisible {
            guard let resolved = validatedMetrics ?? LockScreenIslandMetrics.resolveValidated(for: nil) else {
                return false
            }
            if configuration.attachToCGSSpace && spaceManager.activeSpaceID == nil {
                lastSpaceAudit = spaceManager.prepareSpace()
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
            if diag == nil && configuration.attachToCGSSpace {
                return false
            }
        }
        return true
    }

    @discardableResult
    private func invalidateAllTransitions() -> UInt64 {
        transitionGeneration &+= 1
        containerTransitionTask?.cancel()
        containerTransitionTask = nil
        contentTransitionTask?.cancel()
        contentTransitionTask = nil
        lifecycleTransitionTask?.cancel()
        lifecycleTransitionTask = nil
        hasPendingSpinnerSchedule = false
        isRetractingToHidden = false
        return transitionGeneration
    }

    private func cancelLifecycleOnly() {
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
}
