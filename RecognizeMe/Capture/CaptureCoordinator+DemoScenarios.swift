// SPDX-License-Identifier: GPL-3.0-only
//
//  CaptureCoordinator+DemoScenarios.swift
//  RecognizeMe
//
//  Debug-only deterministic demo and visual verification scenarios triggered by
//  `RECOGNIZEME_DEMO_SCENARIO`.
//

#if DEBUG
import AppKit
import Foundation
import SwiftUI

@MainActor
extension CaptureCoordinator {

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
}
#endif
