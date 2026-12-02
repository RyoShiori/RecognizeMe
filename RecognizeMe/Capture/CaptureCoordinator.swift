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
    var previewLayer: AVCaptureVideoPreviewLayer? = nil
    var hasLiveCameraFrame: Bool = false
    var notchMetrics: NotchPanelMetrics = .resolve(for: nil)

    /// Per-bucket progress exposed for UI & diagnostics.
    var bucketCounts: [FacePoseDirection: Int] = [:]
    var totalCapturedSamples: Int = 0
    var currentTargetBucket: FacePoseDirection? = nil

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
    @ObservationIgnored private let notchController = NotchPanelController()
    @ObservationIgnored private let soundPlayer = SoundEffectPlayer()
    @ObservationIgnored private var captureEngine: FaceCaptureEngine?
    @ObservationIgnored private var lazyRuntimeConsumer: LazyRuntimeEnrollmentConsumer?
    @ObservationIgnored private var sampleConsumer: (any FaceEnrollmentSampleConsumer)?
    @ObservationIgnored private(set) weak var hostAppWindow: NSWindow?

    @ObservationIgnored private var activeRunID = UUID()
    @ObservationIgnored private var lifecycleTask: Task<Void, Never>?
    @ObservationIgnored private var keyDownMonitor: Any?
    @ObservationIgnored private var savingStartedAt: CFAbsoluteTime?

    // MARK: - Init

    init(
        initialStep: EnrollmentFlowStep = .tutorial(.welcome),
        language: AppLocaleOverride? = nil,
        pipelineRuntime: RecognitionPipelineRuntime = RecognitionPipelineRuntime(),
        sampleConsumer: (any FaceEnrollmentSampleConsumer)? = nil,
        initialTarget: FaceEnrollmentTarget = .newPrimary
    ) {
        self.step = initialStep
        self.language = language
        self.pipelineRuntime = pipelineRuntime
        self.enrollmentTarget = initialTarget
        if let sampleConsumer {
            self.lazyRuntimeConsumer = nil
            self.sampleConsumer = sampleConsumer
        } else {
            let lazy = pipelineRuntime.makeLazyEnrollmentConsumer(initialTarget: initialTarget)
            self.lazyRuntimeConsumer = lazy
            self.sampleConsumer = lazy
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

        // Reset capture visual & bucket state before expansion.
        showsSimulatedCameraBackdrop = false
        hasLiveCameraFrame = false
        phase = .initializing
        ringStage = .initial
        fillState = .empty
        activeFeedback = nil
        currentInstruction = .captureCenter
        showCheckmark = false
        savingStartedAt = nil
        bucketCounts = Dictionary(uniqueKeysWithValues: FacePoseDirection.allCases.map { ($0, 0) })
        totalCapturedSamples = 0
        currentTargetBucket = .center

        // Dim & freeze the App window in Waiting State (never hidden or closed).
        step = .capturing
        installCancelKeyMonitor()

        // Show & smoothly expand the Notch Black Panel anchored to the MacBook notch / top bezel.
        presentAndExpandNotchPanel(runID: runID)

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

            await engine.start()
        }
    }

    /// Cancels active enrollment (e.g. via Esc key or `⌘.` during capture): stops camera,
    /// retracts notch panel, brightens App window, and returns to Tutorial.
    func cancelCapture() {
        guard step == .capturing else { return }
        let runID = UUID()
        activeRunID = runID
        cancelTasksAndMonitors()
        soundPlayer.stopAll()
        stopEngine(clearRetainedSamples: true)

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.step = .tutorial(.welcome)
        }
    }

    /// Invoked from `CardinalPosesTimeoutView`'s "Continue with Fewer Angles" button (`ForceCompletionState`).
    /// Calls `FaceCaptureEngine.forceComplete()` so retained samples are finalized, persisted, and delivered
    /// to `sampleConsumer` before transitioning through the Notch saving/checkmark confirmation.
    func continueWithFewerAngles() {
        cancelTasksAndMonitors()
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
        isNotchExpanded = false
        isNotchContentVisible = false
        step = .tutorial(page)
    }

    /// Cleanly tears down all resources (e.g. on app termination / window close).
    func shutdown() {
        activeRunID = UUID()
        cancelTasksAndMonitors()
        soundPlayer.unloadAll()
        stopEngine(clearRetainedSamples: true)
        notchController.closeAndRelease()
        isNotchExpanded = false
        isNotchContentVisible = false
        step = .tutorial(.welcome)
    }

    // MARK: - Pure Event Subscription (`FaceCaptureEngine -> UI`)

    private func handleEngineEvent(_ event: FaceCaptureEvent, runID: UUID) {
        guard activeRunID == runID else { return }

        switch event {
        case .previewLayerReady(let layer):
            previewLayer = layer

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

        case .facePresenceChanged:
            break

        case .centerBucketCompleted:
            guard step == .capturing else { return }
            activeFeedback = nil
            phase = .cardinalCapture
            if ringStage == .initial || ringStage == .expanded {
                ringStage = .segmented
            }
            currentInstruction = .captureCardinals

        case .targetBucketChanged(let target):
            currentTargetBucket = target

        case .bucketCountUpdated(_, _, _, let totalSampleCount, let countsByDirection):
            totalCapturedSamples = totalSampleCount
            bucketCounts = countsByDirection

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

        case .allRequiredBucketsCaptured(let totalSampleCount):
            guard step == .capturing else { return }
            totalCapturedSamples = totalSampleCount
            if phase != .saving && phase != .saved {
                beginSavingVisualTransition(runID: runID)
            }

        case .feedbackChanged(let feedback):
            guard step == .capturing, (phase == .centerCapture || phase == .cardinalCapture) else { return }
            activeFeedback = feedback

        case .cardinalTimeoutReached:
            transitionToCardinalTimeout()

        case .enrollmentCompleted(let batch):
            lastEnrolledUserID = enrollmentTarget.replacingUserID ?? batch.enrollmentID
            if batch.totalSampleCount > 0 {
                totalCapturedSamples = batch.totalSampleCount
                bucketCounts = batch.countByDirection
            }
            if batch.usedFewerAngles {
                runFewerAnglesCompletionChoreography(runID: runID)
            } else {
                beginSavingAndCompletionSequence(runID: runID)
            }

        case .enrollmentFailed(let reason):
            transitionToFailure(reason)

        case .frameTelemetry:
            break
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
        cancelTasksAndMonitors()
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

    private func transitionToFailure(_ reason: EnrollmentFailureReason) {
        let runID = UUID()
        activeRunID = runID
        cancelTasksAndMonitors()
        stopEngine(clearRetainedSamples: true)
        soundPlayer.play(.enrollmentError)

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.retractAndHideNotchPanel(runID: runID)
            guard !Task.isCancelled, self.activeRunID == runID else { return }
            self.step = .failed(reason)
        }
    }

    // MARK: - Notch Panel Expand / Retract Choreography

    private func presentAndExpandNotchPanel(runID: UUID) {
        isNotchExpanded = false
        isNotchContentVisible = false

        notchController.show(metrics: notchMetrics) { [weak self] in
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
        isNotchContentVisible = false
        try? await Task.sleep(for: .milliseconds(110))
        guard !Task.isCancelled, activeRunID == runID else { return }
        isNotchExpanded = false
        try? await Task.sleep(for: .milliseconds(360))
        guard !Task.isCancelled, activeRunID == runID else { return }
        notchController.orderOut()
    }

    // MARK: - Helpers & Keyboard Esc Cancellation

    private func stopEngine(clearRetainedSamples: Bool) {
        captureEngine?.stop(clearRetainedSamples: clearRetainedSamples)
        previewLayer = nil
        hasLiveCameraFrame = false
    }

    private func cancelTasksAndMonitors() {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        removeCancelKeyMonitor()
    }

    private func installCancelKeyMonitor() {
        removeCancelKeyMonitor()
        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.step == .capturing else { return event }
            let isEscape = event.keyCode == 53
            let isCommandPeriod = event.modifierFlags.contains(.command)
                && event.charactersIgnoringModifiers == "."
            if isEscape || isCommandPeriod {
                self.cancelCapture()
                return nil
            }
            return event
        }
    }

    private func removeCancelKeyMonitor() {
        if let monitor = keyDownMonitor {
            NSEvent.removeMonitor(monitor)
            keyDownMonitor = nil
        }
    }

    #if DEBUG
    // MARK: - Deterministic Demo / Verification Scenario Runner (Opt-in via RECOGNIZEME_DEMO_SCENARIO)

    func applyDemoScenarioIfConfigured() {
        guard let scenario = ProcessInfo.processInfo.environment["RECOGNIZEME_DEMO_SCENARIO"],
              !scenario.isEmpty else {
            return
        }

        let targetScreen = hostAppWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        notchMetrics = NotchPanelMetrics.resolve(for: targetScreen)

        switch scenario {
        case "capturing_partial":
            showsSimulatedCameraBackdrop = true
            step = .capturing
            phase = .cardinalCapture
            ringStage = .segmented
            fillState = RingFillState(topFilled: true, rightFilled: true, bottomFilled: false, leftFilled: false)
            activeFeedback = nil
            currentInstruction = .captureCardinals
            showCheckmark = false
            installCancelKeyMonitor()
            presentDemoNotchImmediately()

        case "feedback_too_close":
            showsSimulatedCameraBackdrop = true
            step = .capturing
            phase = .cardinalCapture
            ringStage = .segmented
            fillState = RingFillState(topFilled: true, rightFilled: false, bottomFilled: false, leftFilled: false)
            activeFeedback = .faceTooClose
            currentInstruction = .captureCardinals
            showCheckmark = false
            installCancelKeyMonitor()
            presentDemoNotchImmediately()

        case "feedback_too_dark":
            showsSimulatedCameraBackdrop = true
            step = .capturing
            phase = .centerCapture
            ringStage = .expanded
            fillState = .empty
            activeFeedback = .sceneTooDark
            currentInstruction = .captureCenter
            showCheckmark = false
            installCancelKeyMonitor()
            presentDemoNotchImmediately()

        case "feedback_occluded":
            showsSimulatedCameraBackdrop = true
            step = .capturing
            phase = .cardinalCapture
            ringStage = .segmented
            fillState = RingFillState(topFilled: true, rightFilled: true, bottomFilled: true, leftFilled: false)
            activeFeedback = .faceOccluded
            currentInstruction = .captureCardinals
            showCheckmark = false
            installCancelKeyMonitor()
            presentDemoNotchImmediately()

        case "checkmark":
            showsSimulatedCameraBackdrop = true
            step = .capturing
            phase = .saved
            ringStage = .contracted
            fillState = .allFilled
            activeFeedback = nil
            currentInstruction = .enrollmentSaved
            showCheckmark = true
            installCancelKeyMonitor()
            presentDemoNotchImmediately()

        case "timeout":
            step = .cardinalTimeout

        case "failure":
            step = .failed(.cameraUnavailable)

        case "failure_denied":
            step = .failed(.cameraPermissionDenied)

        case "completed":
            step = .completed(usedFewerAngles: false)

        case "full_flow", "ring_verification":
            runAnimatedDemoFullFlow()

        default:
            break
        }
    }

    private func presentDemoNotchImmediately() {
        isNotchExpanded = true
        isNotchContentVisible = true
        notchController.show(metrics: notchMetrics) { [weak self] in
            if let self {
                NotchCaptureView(coordinator: self, language: self.language)
            }
        }
    }

    /// Replays the full acceptance verification timeline via synthetic `FaceCaptureEvent`s:
    /// 1. Opens immediately as a complete unbroken Liquid Glass circle (`.initial`)
    /// 2. Holds unbroken & motionless for 2.0 s while no face is present (`No Face Detected`)
    /// 3. Face enters -> unified continuous morph `.initial -> .expanded -> .segmented` (zero jump)
    /// 4. Fills all 4 cardinal arcs in blue Liquid Glass -> blurred `.contracted` + Liquid Glass checkmark -> retracts
    private func runAnimatedDemoFullFlow() {
        let runID = UUID()
        activeRunID = runID
        showsSimulatedCameraBackdrop = true
        simulatedFacePresent = false
        step = .capturing
        phase = .centerCapture
        ringStage = .initial
        fillState = .empty
        activeFeedback = .noFaceDetected
        currentInstruction = .captureCenter
        showCheckmark = false
        installCancelKeyMonitor()
        presentAndExpandNotchPanel(runID: runID)

        lifecycleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(2000))
            guard self.activeRunID == runID else { return }

            // Face appears and passes engine frame gates -> IMMEDIATE unbroken circle -> 4-segment morph!
            self.simulatedFacePresent = true
            self.handleEngineEvent(.feedbackChanged(nil), runID: runID)
            self.handleEngineEvent(.qualifiedFaceRecognized, runID: runID)

            // Center bucket reaches 5/5 shortly after -> instruction updates to cardinal head turns.
            try? await Task.sleep(for: .milliseconds(420))
            guard self.activeRunID == runID else { return }
            self.handleEngineEvent(.centerBucketCompleted(sampleCount: 5), runID: runID)

            let directions: [FacePoseDirection] = [.north, .east, .south, .west]
            for (idx, direction) in directions.enumerated() {
                try? await Task.sleep(for: .milliseconds(850))
                guard self.activeRunID == runID else { return }
                let order = CardinalFillOrder(rawValue: idx + 1)
                self.handleEngineEvent(.bucketCompleted(direction: direction, cardinalFillOrder: order), runID: runID)
            }

            self.handleEngineEvent(.allRequiredBucketsCaptured(totalSampleCount: 25), runID: runID)
            let emptyBatch = EnrollmentSampleBatch(
                enrollmentID: UUID(),
                createdAt: Date(),
                usedFewerAngles: false,
                configurationDisplayAngle: FaceCaptureConfiguration.defaultMac.macDisplayAngleDegrees,
                effectivePitchOffsetDegrees: FaceCaptureConfiguration.defaultMac.effectivePitchOffsetDegrees,
                samplesByDirection: [:]
            )
            self.handleEngineEvent(.enrollmentCompleted(emptyBatch), runID: runID)
        }
    }
    #endif
}
