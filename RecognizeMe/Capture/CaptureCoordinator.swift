// SPDX-License-Identifier: GPL-3.0-only
//
//  CaptureCoordinator.swift
//  RecognizeMe
//
//  Central `@Observable @MainActor` UI state machine subscribing strictly to `FaceCaptureEngine`'s
//  `FaceCaptureEvent` stream (zero direct camera / Vision / pose-angle / debounce logic here):
//    - Page 1 Tutorial (`.welcome` / `.howToSetUp`) — zero camera startup!
//    - Notch Black Panel expand/retract (`NotchPanelController`)
//    - Shared `FaceCaptureEngine` (`AVCaptureSession` + `AVCaptureVideoPreviewLayer` + 9-bucket Vision pipeline)
//    - Ring stage & 4-segment `RingFillState` + fill-order audio (`SoundEffectPlayer`)
//    - 60.0 s cardinal timeout -> `CardinalPosesTimeoutView` (3 buttons) -> `engine.forceComplete()`
//    - 120.0 s overall timeout / camera failure -> `EnrollmentFailureView` (2 buttons) + `EnrollmentError.wav`
//    - Completion blur + contracted ring + Liquid Glass checkmark dwell -> Notch retract -> App completion state
//    - Keyboard `Esc` / `⌘.` cancellation during capture
//

import AppKit
import AVFoundation
import Foundation
import Observation
import SwiftUI
import Synchronization

@Observable
@MainActor
final class CaptureCoordinator {

    // MARK: - Observable UI State

    var step: EnrollmentFlowStep
    var phase: CapturePhase = .initializing
    var ringStage: RingStage = .initial
    var fillState: RingFillState = .empty
    var activeFeedback: CaptureFeedback? = nil
    var currentInstruction: CaptureInstruction? = nil
    var showCheckmark: Bool = false

    var isNotchExpanded: Bool = false
    var isNotchContentVisible: Bool = false
    var isCancellingCapture: Bool = false
    var previewLayer: AVCaptureVideoPreviewLayer? = nil
    var hasLiveCameraFrame: Bool = false
    /// Smoothed face centre (`0...1`, Vision bottom-left) in the visible 1:1 camera square.
    /// Drives the gentle Center Stage style drift of the notch preview; `nil` before a face is found.
    var previewFaceCenter: CGPoint? = nil
    var notchMetrics: NotchPanelMetrics = .resolve(for: nil)
    var externalCameraIdentity: CameraDeviceIdentity? = nil

    /// True only when running an explicit `RECOGNIZEME_DEMO_SCENARIO` without a live camera feed.
    var showsSimulatedCameraBackdrop: Bool = false
    /// Controls demo backdrop face silhouette visibility during `ring_verification` demo.
    var simulatedFacePresent: Bool = true

    var language: AppLocaleOverride? = nil
    /// Target face slot for the current/upcoming enrollment session (Primary or Alternate, new or in-place replace).
    var enrollmentTarget: FaceEnrollmentTarget = .newPrimary
    /// Template UUID registered by the most recent completed enrollment (used by "Set Up Again" to replace in-place).
    private(set) var lastEnrolledUserID: UUID? = nil

    // MARK: - Private Services & Tasks

    @ObservationIgnored let pipelineRuntime: RecognitionPipelineRuntime
    @ObservationIgnored let externalCameraApprovalStore: ExternalCameraApprovalStore
    @ObservationIgnored let notchController = NotchPanelController()
    @ObservationIgnored private let soundPlayer = SoundEffectPlayer()
    @ObservationIgnored private var captureEngine: FaceCaptureEngine?
    @ObservationIgnored private var lazyRuntimeConsumer: LazyRuntimeEnrollmentConsumer?
    @ObservationIgnored private var sampleConsumer: (any FaceEnrollmentSampleConsumer)?
    @ObservationIgnored private(set) weak var hostAppWindow: NSWindow?
    /// Direct in-process status refresh callback wired by `RecognizeMeAppDelegate` (avoids self-IPC round-trips).
    @ObservationIgnored var onStatusRefreshNeeded: (@MainActor () -> Void)?

    @ObservationIgnored var activeRunID = UUID()
    @ObservationIgnored var lifecycleTask: Task<Void, Never>?
    @ObservationIgnored private var keyDownMonitor: Any?
    @ObservationIgnored private var globalKeyDownMonitor: Any?
    @ObservationIgnored private var systemInterruptObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var distributedInterruptObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var savingStartedAt: CFAbsoluteTime?
    @ObservationIgnored private var isNotchPresented: Bool = false
    @ObservationIgnored private let externalCameraConfirmationBox = ExternalCameraConfirmationBox()
    @ObservationIgnored private(set) var externalCameraConsentFlow = ExternalCameraConsentFlow()

    // MARK: - Init

    init(
        initialStep: EnrollmentFlowStep = .tutorial(.welcome),
        language: AppLocaleOverride? = nil,
        pipelineRuntime: RecognitionPipelineRuntime = RecognitionPipelineRuntime(),
        externalCameraApprovalStore: ExternalCameraApprovalStore = ExternalCameraApprovalStore(),
        sampleConsumer: (any FaceEnrollmentSampleConsumer)? = nil,
        captureEngine: FaceCaptureEngine? = nil,
        initialTarget: FaceEnrollmentTarget = .newPrimary,
        onStatusRefreshNeeded: (@MainActor () -> Void)? = nil
    ) {
        self.step = initialStep
        self.language = language
        self.pipelineRuntime = pipelineRuntime
        self.externalCameraApprovalStore = externalCameraApprovalStore
        self.captureEngine = captureEngine
        self.enrollmentTarget = initialTarget
        self.onStatusRefreshNeeded = onStatusRefreshNeeded
        if let sampleConsumer {
            self.lazyRuntimeConsumer = nil
            self.sampleConsumer = sampleConsumer
        } else {
            let lazy = pipelineRuntime.makeLazyEnrollmentConsumer(initialTarget: initialTarget)
            self.lazyRuntimeConsumer = lazy
            self.sampleConsumer = lazy
        }
    }

    deinit {
        externalCameraConfirmationBox.take()?.resume(returning: false)
    }

    private func completeEnrollment(_ batch: EnrollmentSampleBatch, runID: UUID) {
        let targetUserID = enrollmentTarget.replacingUserID ?? batch.enrollmentID
        guard let approvalIdentity = externalCameraConsentFlow.approvalIdentity(enrollmentSucceeded: true) else {
            let adjudicator = pipelineRuntime.adjudicator
            Task { await adjudicator.commitEnrolledTemplate(userID: targetUserID) }
            finishEnrollmentPresentation(batch, runID: runID)
            return
        }
        let approval = ExternalCameraApprovalRecord(identity: approvalIdentity)
        let approvalStore = externalCameraApprovalStore
        let adjudicator = pipelineRuntime.adjudicator

        // Disable Esc/⌘. cancellation once template persistence has succeeded and Keychain approval commit starts.
        removeCancelKeyMonitor()
        lifecycleTask?.cancel()
        lifecycleTask = Task { @MainActor [weak self] in
            let didSave = await Task.detached(priority: .utility) {
                do {
                    try approvalStore.save(approval)
                    return true
                } catch {
                    NSLog("RecognizeMe: failed to save external camera approval: \(error)")
                    return false
                }
            }.value
            guard didSave else {
                // Transactional rollback: never leave a silent half-baked state where a face template
                // was persisted to TemplateVault while persisting its Keychain camera approval failed.
                await adjudicator.rollbackEnrolledTemplate(userID: targetUserID)
                self?.onStatusRefreshNeeded?()
                guard let self, self.activeRunID == runID, !Task.isCancelled else { return }
                self.transitionToFailure(.sessionInterrupted)
                return
            }
            await adjudicator.commitEnrolledTemplate(userID: targetUserID)
            self?.onStatusRefreshNeeded?()
            guard let self, self.activeRunID == runID, !Task.isCancelled else { return }
            self.finishEnrollmentPresentation(batch, runID: runID)
        }
    }

    private func finishEnrollmentPresentation(_ batch: EnrollmentSampleBatch, runID: UUID) {
        guard activeRunID == runID else { return }
        externalCameraConsentFlow.reset()
        lastEnrolledUserID = enrollmentTarget.replacingUserID ?? batch.enrollmentID
        if batch.usedFewerAngles {
            runFewerAnglesCompletionChoreography(runID: runID)
        } else {
            beginSavingAndCompletionSequence(runID: runID)
        }
    }

    // MARK: - Window Attachment & Guidance Resolution

    func attachHostWindow(_ window: NSWindow?) {
        guard let window else { return }
        self.hostAppWindow = window
    }

    func setSampleConsumer(_ consumer: (any FaceEnrollmentSampleConsumer)?) {
        self.lazyRuntimeConsumer = consumer as? LazyRuntimeEnrollmentConsumer
        self.sampleConsumer = consumer
        captureEngine?.sampleConsumer = consumer
    }

    /// Configures the enrollment target (Primary / Alternate, add / safe in-place replace) and resets to Tutorial.
    func prepareEnrollment(target: FaceEnrollmentTarget, initialPage: TutorialPage = .welcome) {
        enrollmentTarget = target
        lastEnrolledUserID = nil
        lazyRuntimeConsumer?.setTarget(target)
        returnToTutorial(initialPage)
    }

    /// Invoked from `EnrollmentCompleteView`'s "Set Up Again" button so re-enrolling immediately
    /// replaces the face that was just registered instead of creating a duplicate slot.
    func setUpAgainForCurrentRole() {
        if let enrolledID = lastEnrolledUserID {
            let replacement = FaceEnrollmentTarget.replace(userID: enrolledID, role: enrollmentTarget.role)
            enrollmentTarget = replacement
            lazyRuntimeConsumer?.setTarget(replacement)
        }
        returnToTutorial(.welcome)
    }

    func resolvedGuidance(language: AppLocaleOverride? = nil) -> GuidanceDisplayContent {
        CaptureStrings.resolveGuidance(
            feedback: activeFeedback,
            instruction: currentInstruction,
            language: language
        )
    }

    // MARK: - Public User Actions

    /// Called ONLY when the user taps "Continue" on `.howToSetUp`, or "Try Again" on Timeout / Failure.
    func startCapture() {
        cancelTasksAndMonitors()
        soundPlayer.stopAll()
        soundPlayer.preloadAll()

        let runID = UUID()
        activeRunID = runID
        lazyRuntimeConsumer?.setTarget(enrollmentTarget)

        // Resolve notch metrics preferring the built-in camera display (matching lock-screen island).
        let targetScreen = LockScreenIslandMetrics.preferredTargetScreen()
            ?? hostAppWindow?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        notchMetrics = NotchPanelMetrics.resolve(for: targetScreen)

        // Reset capture visual & bucket state before camera startup.
        showsSimulatedCameraBackdrop = false
        previewLayer = nil
        hasLiveCameraFrame = false
        isCancellingCapture = false
        phase = .initializing
        ringStage = .initial
        fillState = .empty
        activeFeedback = nil
        currentInstruction = .captureCenter
        showCheckmark = false
        savingStartedAt = nil
        externalCameraIdentity = nil
        externalCameraConsentFlow.reset()

        // Transition App window into calm Waiting State (with interactive Cancel button).
        step = .capturing
        installCancelKeyMonitor()

        let sessionContext = "role=\(enrollmentTarget.role.rawValue) anchor=\(notchMetrics.anchorKind == .physicalNotch ? "physicalNotch" : "topEdgeFallback")"

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // Instantiate & start the decoupled FaceCaptureEngine ONLY now (never during Tutorial Page 1).
            let engine = self.captureEngine ?? FaceCaptureEngine(
                configuration: .defaultMac,
                sampleConsumer: self.sampleConsumer
            )
            engine.sampleConsumer = self.sampleConsumer
            engine.onEvent = { [weak self] event in
                self?.handleEngineEvent(event, runID: runID)
            }
            self.captureEngine = engine

            let approvalStore = self.externalCameraApprovalStore
            let approvedExternalCamera = await Task.detached(priority: .utility) {
                do {
                    return try approvalStore.load()?.matchIdentity
                } catch {
                    NSLog("RecognizeMe: failed to read external camera approval: \(error)")
                    return nil
                }
            }.value
            await engine.start(
                sessionContext: sessionContext,
                approvedExternalCamera: approvedExternalCamera,
                confirmExternalCamera: { [weak self] identity in
                    guard let self else { return false }
                    return await self.confirmExternalCameraUse(identity)
                }
            )
        }
    }

    func confirmExternalCameraUse(_ identity: CameraDeviceIdentity) async -> Bool {
        guard !externalCameraConfirmationBox.hasPending, !Task.isCancelled else {
            return false
        }

        let box = externalCameraConfirmationBox
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                guard box.install(continuation) else {
                    continuation.resume(returning: false)
                    return
                }
                externalCameraIdentity = identity
                step = .confirmingExternalCamera
            }
        } onCancel: {
            box.take()?.resume(returning: false)
        }
    }

    func approveExternalCameraUse() {
        guard externalCameraConfirmationBox.hasPending,
              step == .confirmingExternalCamera else {
            return
        }
        if let externalCameraIdentity {
            externalCameraConsentFlow.confirm(externalCameraIdentity)
        }
        step = .capturing
        finishExternalCameraConfirmation(accepted: true)
    }

    func rejectExternalCameraUse() {
        cancelCapture(source: "external_camera_declined")
    }

    private func finishExternalCameraConfirmation(accepted: Bool) {
        guard let continuation = externalCameraConfirmationBox.take() else { return }
        if !accepted {
            externalCameraIdentity = nil
        }
        continuation.resume(returning: accepted)
    }

    /// Cancels active enrollment (via Notch close button, Waiting Cancel button, Esc/⌘., external camera decline, or screen lock/sleep):
    /// stops camera, retracts notch panel, brightens App window, and returns to Tutorial.
    func cancelCapture(source: String = "user") {
        guard (step == .capturing || step == .confirmingExternalCamera),
              phase != .saved,
              !isCancellingCapture else {
            return
        }
        let wasConfirmingExternalCamera = step == .confirmingExternalCamera
        isCancellingCapture = true
        let lastFeedback = activeFeedback
        captureEngine?.recordSessionAudit(
            event: "session_cancelled",
            detail: "source=\(source)",
            feedback: lastFeedback
        )

        let runID = UUID()
        activeRunID = runID
        cancelTasksAndMonitors()
        soundPlayer.stopAll()
        stopEngine(clearRetainedSamples: true)
        notchController.setIgnoresMouseEvents(true)

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if wasConfirmingExternalCamera {
                self.isCancellingCapture = false
                self.step = .tutorial(.welcome)
                return
            }
            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.isCancellingCapture = false
            self.step = .tutorial(.welcome)
        }
    }

    /// Invoked from `CardinalPosesTimeoutView`'s "Continue with Fewer Angles" button (`ForceCompletionState`).
    /// Calls `FaceCaptureEngine.forceComplete()` so retained samples are finalized, persisted, and delivered
    /// to `sampleConsumer` before transitioning through the Notch saving/checkmark confirmation.
    func continueWithFewerAngles() {
        // Preserve confirmed external-camera consent across the 60 s cardinal timeout -> fewer-angles path
        // so Keychain approval is still persisted when `forceComplete()` finishes enrollment.
        cancelTasksAndMonitors(resetExternalCameraConsent: false)
        soundPlayer.stopAll()

        let runID = UUID()
        activeRunID = runID
        lazyRuntimeConsumer?.setTarget(enrollmentTarget)

        if let engine = captureEngine {
            engine.onEvent = { [weak self] event in
                self?.handleEngineEvent(event, runID: runID)
            }
            engine.forceComplete()
        } else {
            #if DEBUG
            // Fallback for standalone demo preview (`RECOGNIZEME_DEMO_SCENARIO=timeout`) without a live session.
            runFewerAnglesCompletionChoreography(runID: runID)
            #else
            step = .failed(.cameraUnavailable)
            #endif
        }
    }

    /// Returns cleanly to Page 1 Tutorial from Timeout / Failure / Completed states.
    func returnToTutorial(_ page: TutorialPage = .welcome) {
        activeRunID = UUID()
        cancelTasksAndMonitors()
        soundPlayer.stopAll()
        stopEngine(clearRetainedSamples: true)
        notchController.orderOut()
        isNotchPresented = false
        isNotchExpanded = false
        isNotchContentVisible = false
        isCancellingCapture = false
        step = .tutorial(page)
    }

    /// Cleanly tears down all resources (e.g. on app termination / window close).
    func shutdown(reason: String = "window_closed") {
        if (step == .capturing || step == .confirmingExternalCamera), phase != .saved, !isCancellingCapture {
            captureEngine?.recordSessionAudit(
                event: "session_cancelled",
                detail: "source=\(reason)",
                feedback: activeFeedback
            )
        }
        activeRunID = UUID()
        cancelTasksAndMonitors()
        soundPlayer.unloadAll()
        stopEngine(clearRetainedSamples: true)
        captureEngine = nil
        previewLayer = nil
        notchController.closeAndRelease()
        isNotchPresented = false
        isNotchExpanded = false
        isNotchContentVisible = false
        isCancellingCapture = false
        step = .tutorial(.welcome)
    }

    // MARK: - Pure Event Subscription (`FaceCaptureEngine -> UI`)

    func handleEngineEvent(_ event: FaceCaptureEvent, runID: UUID) {
        guard activeRunID == runID else { return }

        switch event {
        case .cameraSelected(let identity):
            externalCameraIdentity = identity
            externalCameraConsentFlow.recordSelection(identity)

        case .externalCameraDisconnected:
            guard step == .confirmingExternalCamera || step == .capturing else { return }
            finishExternalCameraConfirmation(accepted: false)
            // Confirmation-screen or pre-confirmation disconnect lands directly on `.noCameraDetected` without error audio.
            transitionToFailure(.noCameraDetected, playErrorSound: false)

        case .enrollmentCancelled:
            guard step == .confirmingExternalCamera || step == .capturing else { return }
            cancelCapture()

        case .previewLayerReady(let layer):
            // External-camera consent is completed before the engine configures and exposes its preview layer.
            previewLayer = layer
            previewFaceCenter = nil
            presentAndExpandNotchPanel(runID: runID)

        case .firstFrameRendered:
            hasLiveCameraFrame = true
            if phase == .initializing {
                // Keep `ringStage == .initial` (unbroken full circle); ring expands/segments strictly on face events.
                phase = .centerCapture
                currentInstruction = .captureCenter
            }

        case .qualifiedFaceRecognized:
            guard step == .capturing else { return }
            // Split unbroken 360° Liquid Glass ring into 4 segments IMMEDIATELY on the first qualified
            // face frame (never waits for `center` bucket to reach 5/5).
            activeFeedback = nil
            if ringStage == .initial || ringStage == .expanded {
                ringStage = .segmented
            }

        case .centerBucketCompleted:
            guard step == .capturing else { return }
            activeFeedback = nil
            phase = .cardinalCapture
            if ringStage == .initial || ringStage == .expanded {
                ringStage = .segmented
            }
            currentInstruction = .captureCardinals

        case .targetBucketChanged, .bucketCountUpdated, .frameTelemetry:
            break

        case .bucketCompleted(let direction, let cardinalFillOrder):
            guard step == .capturing, let segment = direction.ringSegment else { return }
            if fillState.markFilled(segment) {
                activeFeedback = nil
                let order = cardinalFillOrder
                    ?? CardinalFillOrder(rawValue: fillState.filledCount)
                    ?? .fourth
                soundPlayer.play(.capturedCardinal(order))
                if fillState.isAllFilled && phase == .centerCapture {
                    // All 4 cardinal segments are filled while straight-ahead `center` still needs frames.
                    currentInstruction = .savingEnrollment
                }
            }

        case .allRequiredBucketsCaptured:
            guard step == .capturing else { return }
            if phase != .saving && phase != .saved {
                beginSavingVisualTransition(runID: runID)
            }

        case .feedbackChanged(let feedback):
            guard step == .capturing, (phase == .centerCapture || phase == .cardinalCapture) else { return }
            activeFeedback = feedback

        case .previewFaceCenterChanged(let center):
            guard step == .capturing, !isCancellingCapture, let center else { return }
            // Exponential smoothing (~0.3 per analyzed frame) removes Vision box jitter before the
            // view animates the rest of the way.
            let previous = previewFaceCenter ?? center
            previewFaceCenter = CGPoint(
                x: previous.x + (center.x - previous.x) * 0.3,
                y: previous.y + (center.y - previous.y) * 0.3
            )

        case .cardinalTimeoutReached:
            transitionToCardinalTimeout()

        case .enrollmentCompleted(let batch):
            completeEnrollment(batch, runID: runID)

        case .enrollmentFailed(let reason):
            transitionToFailure(reason)
        }
    }

    // MARK: - Completion, Timeout & Failure Transitions

    private func beginSavingVisualTransition(runID: UUID) {
        // Enter `.saving` ("Look straight ahead.") while keeping the live camera feed sharp/unblurred.
        // Keep Escape/⌘. active during `.saving` and arm a 15 s watchdog so a stalled persistence step
        // can never trap the user with an active camera LED.
        phase = .saving
        activeFeedback = nil
        currentInstruction = .savingEnrollment
        savingStartedAt = CFAbsoluteTimeGetCurrent()

        lifecycleTask?.cancel()
        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(360))
            guard self.activeRunID == runID, !Task.isCancelled else { return }
            self.ringStage = .connected

            try? await Task.sleep(for: .seconds(15.0))
            guard self.activeRunID == runID, !Task.isCancelled, self.phase == .saving else { return }
            self.transitionToFailure(.sessionInterrupted)
        }
    }

    private func beginSavingAndCompletionSequence(runID: UUID) {
        if phase != .saving && phase != .saved {
            phase = .saving
            activeFeedback = nil
            currentInstruction = .savingEnrollment
            savingStartedAt = CFAbsoluteTimeGetCurrent()
        }
        let startedAt = savingStartedAt ?? CFAbsoluteTimeGetCurrent()

        lifecycleTask?.cancel()
        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }

            // 1. Ensure the 4 blue arcs connect seamlessly into a full-size 360° circle (`.connected`)
            //    while the camera preview remains sharp under the "Look straight ahead." prompt.
            let connectDelay = 0.36
            let elapsed = CFAbsoluteTimeGetCurrent() - startedAt
            if self.ringStage != .connected && self.ringStage != .contracted {
                let remainingToConnect = max(0.0, connectDelay - elapsed)
                if remainingToConnect > 0 {
                    try? await Task.sleep(for: .seconds(remainingToConnect))
                }
                guard self.activeRunID == runID, !Task.isCancelled else { return }
                self.ringStage = .connected
            }

            // 2. Hold the full-size connected blue ring during `.saving` ("Look straight ahead.").
            let totalSavingTarget = connectDelay + CaptureConstants.savingHoldDurationSeconds
            let remainingHold = max(0.0, totalSavingTarget - (CFAbsoluteTimeGetCurrent() - startedAt))
            if remainingHold > 0 {
                try? await Task.sleep(for: .seconds(remainingHold))
            }
            guard self.activeRunID == runID, !Task.isCancelled else { return }

            // 3. All enrollment finished -> disable Escape and trigger ALL THREE simultaneously:
            //    (a) Full-size connected blue ring shrinks smoothly (`212 pt -> 134 pt`, `.contracted`)
            //    (b) Live camera preview smoothly Gaussian-blurs (`phase = .saved`)
            //    (c) Liquid Glass StrokedCheckmark draws inside the shrinking ring (`showCheckmark = true`)
            self.removeCancelKeyMonitor()
            self.notchController.setIgnoresMouseEvents(true)
            self.phase = .saved
            self.ringStage = .contracted
            self.showCheckmark = true
            self.currentInstruction = .enrollmentSaved
            self.soundPlayer.play(.enrollmentCompleted)

            try? await Task.sleep(for: .seconds(CaptureConstants.completionDwellDurationSeconds))
            guard self.activeRunID == runID, !Task.isCancelled else { return }

            self.stopEngine(clearRetainedSamples: true)
            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.soundPlayer.unloadAll()
            self.step = .completed(usedFewerAngles: false)
        }
    }

    private func runFewerAnglesCompletionChoreography(runID: UUID) {
        let targetScreen = LockScreenIslandMetrics.preferredTargetScreen()
            ?? hostAppWindow?.screen
            ?? NSScreen.main
            ?? NSScreen.screens.first
        notchMetrics = NotchPanelMetrics.resolve(for: targetScreen)

        showsSimulatedCameraBackdrop = false
        previewLayer = nil
        hasLiveCameraFrame = false
        phase = .saving
        ringStage = .connected
        fillState = .allFilled
        activeFeedback = nil
        currentInstruction = .savingEnrollment
        showCheckmark = false

        step = .capturing
        presentAndExpandNotchPanel(runID: runID)

        lifecycleTask?.cancel()
        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(420))
            guard self.activeRunID == runID, !Task.isCancelled else { return }

            self.phase = .saved
            self.ringStage = .contracted
            self.showCheckmark = true
            self.currentInstruction = .enrollmentSaved
            self.soundPlayer.play(.enrollmentCompleted)

            // Hold steadily at the completed contracted ring + checkmark (no further shrinking) before retracting.
            try? await Task.sleep(for: .seconds(CaptureConstants.completionDwellDurationSeconds))
            guard self.activeRunID == runID, !Task.isCancelled else { return }

            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.soundPlayer.unloadAll()
            self.step = .completed(usedFewerAngles: true)
        }
    }

    private func transitionToCardinalTimeout() {
        let runID = UUID()
        activeRunID = runID
        // Retain external-camera consent state so choosing "Continue with Fewer Angles" persists Keychain approval.
        cancelTasksAndMonitors(resetExternalCameraConsent: false)
        // Engine already stopped camera while retaining samples for `forceComplete()`;
        // clear only our local preview references.
        previewLayer = nil
        hasLiveCameraFrame = false
        soundPlayer.play(.enrollmentError)

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.step = .cardinalTimeout
        }
    }

    private func transitionToFailure(_ reason: EnrollmentFailureReason, playErrorSound: Bool = true) {
        let shouldRetractNotch = isNotchExpanded || isNotchContentVisible
        let runID = UUID()
        activeRunID = runID
        cancelTasksAndMonitors()
        stopEngine(clearRetainedSamples: true)
        if playErrorSound {
            soundPlayer.play(.enrollmentError)
        }

        // Skip the 470 ms notch retract animation whenever the notch panel was never expanded.
        guard shouldRetractNotch else {
            if isNotchPresented {
                notchController.orderOut()
                isNotchPresented = false
            }
            isNotchExpanded = false
            isNotchContentVisible = false
            step = .failed(reason)
            return
        }

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.step = .failed(reason)
        }
    }

    // MARK: - Notch Panel Expand / Retract Choreography

    /// Gentle Center Stage style drift for the live notch preview: a pan of at most 5.5 % of the
    /// preview card, plus the smallest zoom that keeps its edges covered. Deliberately small: the
    /// framing gates still judge the raw frame, so the drift must never make a clearly off-centre
    /// face look centred.
    var previewFollowTransform: (zoom: CGFloat, offset: CGSize) {
        guard let center = previewFaceCenter,
              step == .capturing,
              !isCancellingCapture,
              phase != .saved else {
            return (1.0, .zero)
        }

        let gain: CGFloat = 0.6
        let maxPan: CGFloat = 0.055
        // Vision y grows upward, SwiftUI offsets grow downward -> flip y.
        let dx = min(maxPan, max(-maxPan, (0.5 - CGFloat(center.x)) * gain))
        let dy = min(maxPan, max(-maxPan, (CGFloat(center.y) - 0.5) * gain))
        let pan = max(abs(dx), abs(dy))
        let zoom = 1.02 + 2.0 * pan
        return (zoom, CGSize(width: dx, height: dy))
    }

    func presentAndExpandNotchPanel(runID: UUID) {
        isNotchPresented = true
        isNotchExpanded = false
        isNotchContentVisible = false

        notchController.show(metrics: notchMetrics, ignoresMouseEvents: false) { [weak self] in
            if let self {
                NotchCaptureView(coordinator: self, language: self.language)
            }
        }

        // Kick off unified expand from physical notch footprint immediately so the complete unbroken ring
        // is present from the very first visible frame with zero delayed arc pop-in.
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.isNotchExpanded = true
            self.isNotchContentVisible = true
        }
    }

    private func retractAndHideNotchPanel(runID: UUID) async {
        guard !Task.isCancelled, activeRunID == runID else { return }
        notchController.setIgnoresMouseEvents(true)
        guard isNotchExpanded || isNotchContentVisible else {
            if isNotchPresented {
                notchController.orderOut()
                isNotchPresented = false
            }
            return
        }
        isNotchContentVisible = false
        try? await Task.sleep(for: .milliseconds(110))
        guard !Task.isCancelled, activeRunID == runID else { return }
        isNotchExpanded = false
        try? await Task.sleep(for: .milliseconds(360))
        guard !Task.isCancelled, activeRunID == runID else { return }
        notchController.orderOut()
        isNotchPresented = false
    }

    // MARK: - Helpers & Keyboard Esc Cancellation

    private func stopEngine(clearRetainedSamples: Bool) {
        captureEngine?.stop(clearRetainedSamples: clearRetainedSamples)
        previewLayer = nil
        hasLiveCameraFrame = false
    }

    private func cancelTasksAndMonitors(resetExternalCameraConsent: Bool = true) {
        finishExternalCameraConfirmation(accepted: false)
        if resetExternalCameraConsent {
            externalCameraConsentFlow.reset()
        }
        lifecycleTask?.cancel()
        lifecycleTask = nil
        removeCancelKeyMonitor()
    }

    func installCancelKeyMonitor() {
        removeCancelKeyMonitor()
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  (self.step == .capturing || self.step == .confirmingExternalCamera),
                  self.phase != .saved else {
                return event
            }
            let isEscape = event.keyCode == 53
            let isCommandPeriod = event.modifierFlags.contains(.command)
                && event.charactersIgnoringModifiers == "."
            if isEscape || isCommandPeriod {
                self.cancelCapture(source: isEscape ? "escape_key" : "command_period")
                return nil
            }
            return event
        }

        // Also listen globally for Escape while live capture is expanded so switching focus
        // to another window never strands the floating Notch panel on top of all spaces.
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.step == .capturing, self.phase != .saved else { return }
                self.cancelCapture(source: "global_escape_key")
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepNames: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
        ]
        systemInterruptObservers = sleepNames.map { name in
            wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          (self.step == .capturing || self.step == .confirmingExternalCamera),
                          self.phase != .saved else { return }
                    self.cancelCapture(source: "system_sleep")
                }
            }
        }

        let dnc = DistributedNotificationCenter.default()
        let lockObs = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Anchor against WindowServer ground truth so spoofed notifications cannot DoS enrollment.
                guard LockScreenSessionMonitor.queryCGSessionIsLocked() else { return }
                guard let self,
                      (self.step == .capturing || self.step == .confirmingExternalCamera),
                      self.phase != .saved else { return }
                self.cancelCapture(source: "screen_locked")
            }
        }
        distributedInterruptObservers = [lockObs]
    }

    private func removeCancelKeyMonitor() {
        if let monitor = keyDownMonitor {
            NSEvent.removeMonitor(monitor)
            keyDownMonitor = nil
        }
        if let monitor = globalKeyDownMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyDownMonitor = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in systemInterruptObservers {
            wsCenter.removeObserver(obs)
        }
        systemInterruptObservers.removeAll()
        let dnc = DistributedNotificationCenter.default()
        for obs in distributedInterruptObservers {
            dnc.removeObserver(obs)
        }
        distributedInterruptObservers.removeAll()
    }
}

private nonisolated final class ExternalCameraConfirmationBox: Sendable {
    private let continuation = Mutex<CheckedContinuation<Bool, Never>?>(nil)

    var hasPending: Bool {
        continuation.withLock { $0 != nil }
    }

    func install(_ next: CheckedContinuation<Bool, Never>) -> Bool {
        continuation.withLock { current in
            guard current == nil else { return false }
            current = next
            return true
        }
    }

    func take() -> CheckedContinuation<Bool, Never>? {
        continuation.withLock { current in
            let existing = current
            current = nil
            return existing
        }
    }
}
