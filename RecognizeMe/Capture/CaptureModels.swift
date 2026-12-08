// SPDX-License-Identifier: GPL-3.0-only
//
//  CaptureModels.swift
//  RecognizeMe
//
//  Enrollment state machine types, ring geometry definitions, feedback/instruction models,
//  and capture timing constants.
//

import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Top-Level Enrollment Flow

/// Top-level presentation state of the RecognizeMe window & Notch capture flow.
enum EnrollmentFlowStep: Equatable, Sendable {
    /// Page 1 tutorial (`.welcome` or `.howToSetUp`). Notch retracted; camera never initialized.
    case tutorial(TutorialPage)

    /// External-camera consent is in the app window before the camera session or preview is opened.
    case confirmingExternalCamera

    /// Active enrollment in the expanded Notch Black Panel; App window stays open, dimmed & frozen.
    case capturing

    /// Notch retracted after checkmark confirmation; App window brightens into completion state.
    case completed(usedFewerAngles: Bool)

    /// 60.0 s cardinal timeout: Notch retracted; App shows 3-button `CardinalPosesTimeoutView`.
    case cardinalTimeout

    /// Session/camera failure: Notch retracted; App shows 2-button `EnrollmentFailureView`.
    case failed(EnrollmentFailureReason)
}

/// Failure cause determining the failure title and optional permission hint.
nonisolated enum EnrollmentFailureReason: Error, Equatable, Sendable {
    case cameraPermissionDenied
    case cameraUnavailable
    case noCameraDetected
    case sessionInterrupted
    case verificationTimeout

    var usesTimeoutTitle: Bool {
        self == .verificationTimeout
    }

    var diagnosticName: String {
        switch self {
        case .cameraPermissionDenied: return "cameraPermissionDenied"
        case .cameraUnavailable: return "cameraUnavailable"
        case .noCameraDetected: return "noCameraDetected"
        case .sessionInterrupted: return "sessionInterrupted"
        case .verificationTimeout: return "verificationTimeout"
        }
    }
}

// MARK: - Capture Phase & Ring Geometry

/// Internal capture phase inside the Notch Black Panel.
enum CapturePhase: Equatable, Sendable {
    /// Camera setup is warming up before the capture panel expands.
    case initializing
    /// Center pose capture (`PoseBucketSetKind.center`): continuous circular framing ring.
    case centerCapture
    /// Four cardinal buckets (`PoseBucketSetKind.cardinals`): 4 independent 90° arcs.
    case cardinalCapture
    /// Full-ring hold while saving enrollment.
    case saving
    /// Saved confirmation (`CaptureCheckmarkView`) prior to notch retract.
    case saved
}

/// Four fixed 90° progress arcs around the capture ring.
nonisolated enum RingSegment: Int, CaseIterable, Identifiable, Hashable, Sendable {
    case top = 0
    case right = 1
    case bottom = 2
    case left = 3

    var id: Int { rawValue }

    /// Start angle in degrees in SwiftUI y-down coordinates.
    var baseStartDegrees: Double {
        switch self {
        case .top: return 225.0
        case .right: return -45.0
        case .bottom: return 45.0
        case .left: return 135.0
        }
    }

    /// End angle in degrees in SwiftUI y-down coordinates.
    var baseEndDegrees: Double {
        switch self {
        case .top: return 315.0
        case .right: return 45.0
        case .bottom: return 135.0
        case .left: return 225.0
        }
    }
}

/// Independent 4-boolean ring fill state.
nonisolated struct RingFillState: Equatable, Hashable, Sendable {
    var topFilled: Bool = false
    var rightFilled: Bool = false
    var bottomFilled: Bool = false
    var leftFilled: Bool = false

    static let empty = RingFillState()
    static let allFilled = RingFillState(
        topFilled: true,
        rightFilled: true,
        bottomFilled: true,
        leftFilled: true
    )

    var filledCount: Int {
        (topFilled ? 1 : 0)
            + (rightFilled ? 1 : 0)
            + (bottomFilled ? 1 : 0)
            + (leftFilled ? 1 : 0)
    }

    var isAllFilled: Bool {
        filledCount == 4
    }

    func isFilled(_ segment: RingSegment) -> Bool {
        switch segment {
        case .top: return topFilled
        case .right: return rightFilled
        case .bottom: return bottomFilled
        case .left: return leftFilled
        }
    }

    mutating func markFilled(_ segment: RingSegment) -> Bool {
        guard !isFilled(segment) else { return false }
        switch segment {
        case .top: topFilled = true
        case .right: rightFilled = true
        case .bottom: bottomFilled = true
        case .left: leftFilled = true
        }
        return true
    }
}

/// Ring appearance stage driving `RingPresentation` (`initial -> expanded -> segmented -> connected -> contracted`).
nonisolated enum RingStage: Equatable, Hashable, Sendable {
    /// Complete unbroken circular Liquid Glass ring shown immediately upon opening and while no face is recognized.
    case initial
    /// Full-diameter unbroken circular Liquid Glass ring once a face enters and is being centered.
    case expanded
    /// 4 separated 90° Liquid Glass arcs after center face recognition succeeds (`pad > 0°`).
    case segmented
    /// All 4 blue Liquid Glass arcs fused into a full-size seamless 360° circle (`pad = 0°`, full diameter)
    /// during `.saving` while the camera preview stays sharp and unblurred.
    case connected
    /// Contracted seamless full-blue Liquid Glass circle (`134 pt`, `pad = 0°`) during `.saved`,
    /// shrinking simultaneously with full-preview Gaussian blur and Liquid Glass checkmark draw.
    case contracted
}

/// Unified animatable presentation model (`VectorArithmetic`) for the capture ring.
/// Unrecognized parts (`fill == 0`) remain clear Liquid Glass; recognized segments (`fill -> 1`) tint blue.
nonisolated struct RingPresentation: Equatable, Sendable, VectorArithmetic {
    var diameter: Double
    var lineWidth: Double
    var rotationDegrees: Double
    /// Half-angle gap between adjacent 90° arcs (`0°` = seamless unbroken 360° circle; `6.5°` = 4 segments).
    var segmentGapDegrees: Double
    /// Continuous fill/dye progress (`0` = transparent clear Liquid Glass, `1` = recognized blue Liquid Glass).
    var fillTop: Double
    var fillRight: Double
    var fillBottom: Double
    var fillLeft: Double

    static let zero = RingPresentation(
        diameter: 0,
        lineWidth: 0,
        rotationDegrees: 0,
        segmentGapDegrees: 0,
        fillTop: 0,
        fillRight: 0,
        fillBottom: 0,
        fillLeft: 0
    )

    static func target(
        stage: RingStage,
        fillState: RingFillState,
        cutoutDiameter: CGFloat = CaptureConstants.ringCutoutDiameter
    ) -> RingPresentation {
        let baseD = Double(cutoutDiameter)
        switch stage {
        case .initial:
            return RingPresentation(
                diameter: baseD * CaptureConstants.ringInitialDiameterRatio,
                lineWidth: Double(CaptureConstants.ringInitialLineWidth),
                rotationDegrees: -45.0,
                segmentGapDegrees: 0.0,
                fillTop: 0.0,
                fillRight: 0.0,
                fillBottom: 0.0,
                fillLeft: 0.0
            )
        case .expanded:
            return RingPresentation(
                diameter: baseD,
                lineWidth: Double(CaptureConstants.ringExpandedLineWidth),
                rotationDegrees: -22.5,
                segmentGapDegrees: 0.0,
                fillTop: 0.0,
                fillRight: 0.0,
                fillBottom: 0.0,
                fillLeft: 0.0
            )
        case .segmented:
            return RingPresentation(
                diameter: baseD,
                lineWidth: Double(CaptureConstants.ringSegmentedLineWidth),
                rotationDegrees: 0.0,
                segmentGapDegrees: CaptureConstants.ringSegmentedPadDegrees,
                fillTop: fillState.topFilled ? 1.0 : 0.0,
                fillRight: fillState.rightFilled ? 1.0 : 0.0,
                fillBottom: fillState.bottomFilled ? 1.0 : 0.0,
                fillLeft: fillState.leftFilled ? 1.0 : 0.0
            )
        case .connected:
            return RingPresentation(
                diameter: baseD,
                lineWidth: Double(CaptureConstants.ringSegmentedLineWidth),
                rotationDegrees: 0.0,
                segmentGapDegrees: 0.0,
                fillTop: 1.0,
                fillRight: 1.0,
                fillBottom: 1.0,
                fillLeft: 1.0
            )
        case .contracted:
            return RingPresentation(
                diameter: baseD * CaptureConstants.ringContractedDiameterRatio,
                lineWidth: Double(CaptureConstants.ringContractedLineWidth),
                rotationDegrees: 0.0,
                segmentGapDegrees: 0.0,
                fillTop: 1.0,
                fillRight: 1.0,
                fillBottom: 1.0,
                fillLeft: 1.0
            )
        }
    }

    func fillProgress(for segment: RingSegment) -> Double {
        switch segment {
        case .top: return fillTop
        case .right: return fillRight
        case .bottom: return fillBottom
        case .left: return fillLeft
        }
    }

    /// Clamped interpolation helper used for deterministic frame verification.
    static func interpolated(from lhs: RingPresentation, to rhs: RingPresentation, t: Double) -> RingPresentation {
        var delta = rhs - lhs
        delta.scale(by: t)
        return lhs + delta
    }

    // MARK: - VectorArithmetic

    static func + (lhs: RingPresentation, rhs: RingPresentation) -> RingPresentation {
        RingPresentation(
            diameter: lhs.diameter + rhs.diameter,
            lineWidth: lhs.lineWidth + rhs.lineWidth,
            rotationDegrees: lhs.rotationDegrees + rhs.rotationDegrees,
            segmentGapDegrees: lhs.segmentGapDegrees + rhs.segmentGapDegrees,
            fillTop: lhs.fillTop + rhs.fillTop,
            fillRight: lhs.fillRight + rhs.fillRight,
            fillBottom: lhs.fillBottom + rhs.fillBottom,
            fillLeft: lhs.fillLeft + rhs.fillLeft
        )
    }

    static func - (lhs: RingPresentation, rhs: RingPresentation) -> RingPresentation {
        RingPresentation(
            diameter: lhs.diameter - rhs.diameter,
            lineWidth: lhs.lineWidth - rhs.lineWidth,
            rotationDegrees: lhs.rotationDegrees - rhs.rotationDegrees,
            segmentGapDegrees: lhs.segmentGapDegrees - rhs.segmentGapDegrees,
            fillTop: lhs.fillTop - rhs.fillTop,
            fillRight: lhs.fillRight - rhs.fillRight,
            fillBottom: lhs.fillBottom - rhs.fillBottom,
            fillLeft: lhs.fillLeft - rhs.fillLeft
        )
    }

    mutating func scale(by rhs: Double) {
        diameter *= rhs
        lineWidth *= rhs
        rotationDegrees *= rhs
        segmentGapDegrees *= rhs
        fillTop *= rhs
        fillRight *= rhs
        fillBottom *= rhs
        fillLeft *= rhs
    }

    var magnitudeSquared: Double {
        diameter * diameter
            + lineWidth * lineWidth
            + rotationDegrees * rotationDegrees
            + segmentGapDegrees * segmentGapDegrees
            + fillTop * fillTop
            + fillRight * fillRight
            + fillBottom * fillBottom
            + fillLeft * fillLeft
    }
}

/// Order in which cardinal buckets were filled.
nonisolated enum CardinalFillOrder: Int, CaseIterable, Hashable, Sendable {
    case first = 1
    case second = 2
    case third = 3
    case fourth = 4
}

// MARK: - Guidance Instructions & Feedback Cases

enum CaptureInstruction: Equatable, Hashable, Sendable {
    case captureCenter
    case captureCardinals
    case savingEnrollment
    case enrollmentSaved
}

nonisolated enum CaptureFeedback: Int, CaseIterable, Equatable, Hashable, Sendable {
    case lowCaptureQuality = 0
    case eyesClosed = 1
    case extremePose = 2
    case sceneTooDark = 3
    case sceneTooBright = 4
    case noFaceDetected = 5
    case multipleFacesDetected = 6
    case faceOccluded = 7
    case faceOffCenter = 8
    case faceTooClose = 9
    case faceTooFar = 10

    var diagnosticName: String {
        switch self {
        case .lowCaptureQuality: return "lowCaptureQuality"
        case .eyesClosed: return "eyesClosed"
        case .extremePose: return "extremePose"
        case .sceneTooDark: return "sceneTooDark"
        case .sceneTooBright: return "sceneTooBright"
        case .noFaceDetected: return "noFaceDetected"
        case .multipleFacesDetected: return "multipleFacesDetected"
        case .faceOccluded: return "faceOccluded"
        case .faceOffCenter: return "faceOffCenter"
        case .faceTooClose: return "faceTooClose"
        case .faceTooFar: return "faceTooFar"
        }
    }
}

/// Resolved guidance text rendered below the live preview (`feedback` takes priority over `instruction`).
struct GuidanceDisplayContent: Equatable, Hashable, Sendable {
    let title: String?
    let subtitle: String?
    let isFeedback: Bool

    var isEmpty: Bool {
        title == nil && subtitle == nil
    }
}

// MARK: - Constants & Palette

nonisolated enum CaptureConstants {
    /// Default cardinal capture timeout (`60.0 s`).
    static let defaultCardinalTimeoutSeconds: TimeInterval = 60.0

    /// Runtime cardinal timeout, optionally overridable via `RECOGNIZEME_TIMEOUT_SECONDS` in Debug builds.
    static var activeCardinalTimeoutSeconds: TimeInterval {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["RECOGNIZEME_TIMEOUT_SECONDS"],
           let parsed = TimeInterval(raw),
           parsed > 0 {
            return parsed
        }
        #endif
        return defaultCardinalTimeoutSeconds
    }

    static let ringCutoutDiameter: CGFloat = 212.0
    static let ringInitialDiameterRatio: Double = 0.88
    static let ringContractedDiameterRatio: Double = 0.632
    static let ringSegmentedPadDegrees: Double = 6.5
    static let ringInitialLineWidth: CGFloat = 7.0
    static let ringExpandedLineWidth: CGFloat = 8.2
    static let ringSegmentedLineWidth: CGFloat = 9.5
    static let ringContractedLineWidth: CGFloat = 9.0

    /// Unified critically damped spring for `RingPresentation` transitions.
    static let ringMorphDuration: Double = 0.56
    static var ringUnifiedAnimation: Animation {
        .spring(duration: ringMorphDuration, bounce: 0.0)
    }

    /// Saving full-ring hold duration before checkmark appears.
    static let savingHoldDurationSeconds: TimeInterval = 0.65

    /// Checkmark visibility dwell duration in the Notch panel before retracting (`EnrollmentCompleted.wav` = 1.701 s).
    static let completionDwellDurationSeconds: TimeInterval = 1.85
}

enum CapturePalette {
    /// System blue (`#007AFF`) for the capture ring and completion checkmark.
    static let ringBlue = Color(red: 0.0, green: 0.478, blue: 1.0)

    /// Lighter ice-blue accent used for debug/HUD highlights.
    static let ringIceBlue = Color(red: 0.42, green: 0.76, blue: 1.0)

    /// Adaptive Apple system green for the completed Face Recognition glyph in the App window.
    static let adaptiveSuccessGreen = Color(nsColor: .systemGreen)
}

// MARK: - Catalog-Backed Enrollment Strings (`Localizable.xcstrings`)

enum CaptureStrings {

    static func instructionText(
        for instruction: CaptureInstruction,
        language: AppLocaleOverride? = nil
    ) -> String {
        switch instruction {
        case .captureCenter:
            return L10n.string("enroll.instruction.captureCenter", localeOverride: language)
        case .captureCardinals:
            return L10n.string("enroll.instruction.captureCardinals", localeOverride: language)
        case .savingEnrollment:
            return L10n.string("enroll.instruction.savingEnrollment", localeOverride: language)
        case .enrollmentSaved:
            return L10n.string("enroll.instruction.enrollmentSaved", localeOverride: language)
        }
    }

    /// Feedback title and subtitle; eyes-closed and occluded cases display subtitle only.
    static func feedbackContent(
        for feedback: CaptureFeedback,
        language: AppLocaleOverride? = nil
    ) -> GuidanceDisplayContent {
        let titleKey: String?
        let subtitleKey: String

        switch feedback {
        case .lowCaptureQuality:
            titleKey = "enroll.feedback.lowCaptureQuality.title"
            subtitleKey = "enroll.feedback.lowCaptureQuality.subtitle"
        case .eyesClosed:
            titleKey = nil
            subtitleKey = "enroll.feedback.faceOrEyesNotVisible.subtitle"
        case .extremePose:
            titleKey = "enroll.feedback.extremePose.title"
            subtitleKey = "enroll.feedback.extremePose.subtitle"
        case .sceneTooDark:
            titleKey = "enroll.feedback.sceneTooDark.title"
            subtitleKey = "enroll.feedback.sceneTooDark.subtitle"
        case .sceneTooBright:
            titleKey = "enroll.feedback.sceneTooBright.title"
            subtitleKey = "enroll.feedback.sceneTooBright.subtitle"
        case .noFaceDetected:
            titleKey = "enroll.feedback.noFaceDetected.title"
            subtitleKey = "enroll.feedback.noFaceDetected.subtitle"
        case .multipleFacesDetected:
            titleKey = "enroll.feedback.multipleFacesDetected.title"
            subtitleKey = "enroll.feedback.multipleFacesDetected.subtitle"
        case .faceOccluded:
            titleKey = nil
            subtitleKey = "enroll.feedback.faceOccluded.subtitle"
        case .faceOffCenter:
            titleKey = "enroll.feedback.faceOffCenter.title"
            subtitleKey = "enroll.feedback.faceOffCenter.subtitle"
        case .faceTooClose:
            titleKey = "enroll.feedback.faceTooClose.title"
            subtitleKey = "enroll.feedback.faceTooClose.subtitle"
        case .faceTooFar:
            titleKey = "enroll.feedback.faceTooFar.title"
            subtitleKey = "enroll.feedback.faceTooFar.subtitle"
        }

        return GuidanceDisplayContent(
            title: titleKey.map { L10n.string($0, localeOverride: language) },
            subtitle: L10n.string(subtitleKey, localeOverride: language),
            isFeedback: true
        )
    }

    /// Resolves guidance display content with priority: Feedback > Instruction > Empty.
    static func resolveGuidance(
        feedback: CaptureFeedback?,
        instruction: CaptureInstruction?,
        language: AppLocaleOverride? = nil
    ) -> GuidanceDisplayContent {
        if let feedback {
            return feedbackContent(for: feedback, language: language)
        }
        if let instruction {
            return GuidanceDisplayContent(
                title: instructionText(for: instruction, language: language),
                subtitle: nil,
                isFeedback: false
            )
        }
        return GuidanceDisplayContent(title: nil, subtitle: nil, isFeedback: false)
    }

    // MARK: - App Window Waiting, Completion, Timeout, & Failure Strings

    static func waitingStatus(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.waiting.status", localeOverride: language)
    }

    static func completedTitle(
        language: AppLocaleOverride? = nil,
        isAlternate: Bool = false
    ) -> String {
        if isAlternate {
            return L10n.string("enroll.complete.alternateTitle", localeOverride: language)
        }
        return instructionText(for: .enrollmentSaved, language: language)
    }

    static func completedMessage(
        usedFewerAngles: Bool,
        language: AppLocaleOverride? = nil,
        isAlternate: Bool = false
    ) -> String {
        if isAlternate {
            return L10n.string(
                usedFewerAngles ? "enroll.complete.alternateMessage.fewerAngles" : "enroll.complete.alternateMessage.full",
                localeOverride: language
            )
        }
        return L10n.string(
            usedFewerAngles ? "enroll.complete.message.fewerAngles" : "enroll.complete.message.full",
            localeOverride: language
        )
    }

    static func doneButtonTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.complete.doneButton", localeOverride: language)
    }

    static func setUpAgainButtonTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.complete.setUpAgainButton", localeOverride: language)
    }

    static func timeoutTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.timeout.title", localeOverride: language)
    }

    static func cardinalTimeoutMessage(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.timeout.message", localeOverride: language)
    }

    static func continueWithFewerAnglesButtonTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.timeout.fewerAnglesButton", localeOverride: language)
    }

    static func failureTitle(reason: EnrollmentFailureReason, language: AppLocaleOverride? = nil) -> String {
        if reason.usesTimeoutTitle {
            return timeoutTitle(language: language)
        }
        switch reason {
        case .noCameraDetected:
            return L10n.string("camera.noDevice.title", localeOverride: language)
        default:
            break
        }
        return L10n.string("enroll.failure.title", localeOverride: language)
    }

    static func failureMessage(
        reason: EnrollmentFailureReason,
        language: AppLocaleOverride? = nil
    ) -> String {
        if reason == .noCameraDetected {
            return L10n.string("camera.noDevice.message", localeOverride: language)
        }
        return L10n.string("enroll.failure.message", localeOverride: language)
    }

    static func cameraPermissionHint(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.failure.cameraPermissionHint", localeOverride: language)
    }

    static func externalCameraConfirmationTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("camera.external.confirm.title", localeOverride: language)
    }

    static func externalCameraConfirmationMessage(language: AppLocaleOverride? = nil) -> String {
        L10n.string("camera.external.confirm.message", localeOverride: language)
    }

    static func externalCameraUseButton(language: AppLocaleOverride? = nil) -> String {
        L10n.string("camera.external.confirm.use", localeOverride: language)
    }

    static func externalCameraCancelButton(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.action.cancel", localeOverride: language)
    }

    static func tryAgainButtonTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.action.tryAgain", localeOverride: language)
    }

    static func cancelButtonTitle(language: AppLocaleOverride? = nil) -> String {
        L10n.string("enroll.action.cancel", localeOverride: language)
    }
}
