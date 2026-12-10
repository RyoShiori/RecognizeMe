#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the standalone lock-screen unlock-gate, reauth-clock, startup-policy, proximity & keychain verification suite (T1-T30).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-unlock-gate-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_unlock_gate"

echo "==> Compiling verify_unlock_gate (with -warnings-as-errors)..."
xcrun swiftc \
    -O \
    -swift-version 6 \
    -default-isolation=MainActor \
    -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -warnings-as-errors \
    -parse-as-library \
    -target arm64-apple-macos15.0 \
    "$ROOT/RecognizeMeShared/SharedUtilities.swift" \
    "$ROOT/RecognizeMeShared/AntiSpoofModelManifest.swift" \
    "$ROOT/RecognizeMeShared/Localization.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMeShared/FaceGlyphPaths.swift" \
    "$ROOT/RecognizeMeShared/UniformCubicBSpline.swift" \
    "$ROOT/RecognizeMe/FaceGlyph/FaceGlyphView.swift" \
    "$ROOT/RecognizeMe/Tutorial/TutorialLayoutConstants.swift" \
    "$ROOT/RecognizeMe/Tutorial/TutorialStrings.swift" \
    "$ROOT/RecognizeMe/Capture/CaptureModels.swift" \
    "$ROOT/RecognizeMe/Capture/SoundEffectPlayer.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/AmbientLightSensorReader.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/EnrollmentAuditLog.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCaptureTypes.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCropExtractor.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FeedbackArbiter.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/PoseBucketClassifier.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/PoseBucketStore.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCapturePipelineWorker.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCaptureEngine.swift" \
    "$ROOT/RecognizeMe/Tutorial/CAPackageBridge.swift" \
    "$ROOT/RecognizeMe/Notch/CaptureRingAndCheckmarkView.swift" \
    "$ROOT/RecognizeMe/Notch/EnrollmentPreviewFollowController.swift" \
    "$ROOT/RecognizeMe/Notch/NotchCaptureView.swift" \
    "$ROOT/RecognizeMe/Notch/NotchPanelController.swift" \
    "$ROOT/RecognizeMe/Notch/NotchPanelShape.swift" \
    "$ROOT/RecognizeMe/Notch/NotchScreenGeometry.swift" \
    "$ROOT/RecognizeMe/Capture/CaptureCoordinator.swift" \
    "$ROOT/RecognizeMe/LockScreen/BiometricCarouselTiming.swift" \
    "$ROOT/RecognizeMe/LockScreen/LAUIBreathingEngine.swift" \
    "$ROOT/RecognizeMe/LockScreen/LAUIShakeAnimationBuilder.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenAnimationEngine.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenCAGlyphViews.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenCAGlyphViews+Deterministic.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenIslandController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenIslandPanelController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightSpec.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightStateMachine.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightLayer.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightBrightnessController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightPanelController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenIslandViews.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenNotchGeometry.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSessionMonitor.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSoundFeedback.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSpaceManager.swift" \
    "$ROOT/RecognizeMe/LockScreen/SkyLightSpaceBridge.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/FacePrintTypes.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/FaceAligner.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/ArcFaceCoreMLProvider.swift" \
    "$ROOT/RecognizeMe/Pipeline/AntiSpoofing/AntiSpoofingSlot.swift" \
    "$ROOT/RecognizeMe/Pipeline/AntiSpoofing/AntiSpoofCoreMLProvider.swift" \
    "$ROOT/RecognizeMe/Pipeline/Calibration/ProbabilityCalibrator.swift" \
    "$ROOT/RecognizeMe/Pipeline/Boundary/AdjudicationBoundary.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/EscrowSecretVault.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/TemplateVault.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/ExternalCameraApprovalStore.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/TemplateEvolutionAlgorithms.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/UnlockAdjudicator.swift" \
    "$ROOT/RecognizeMe/Pipeline/Matching/IdentityMatcher.swift" \
    "$ROOT/RecognizeMe/Pipeline/Matching/DualVerdictCoordinator.swift" \
    "$ROOT/RecognizeMe/Pipeline/Sessions/AuthenticationSession.swift" \
    "$ROOT/RecognizeMe/Pipeline/Sessions/EnrollmentSession.swift" \
    "$ROOT/RecognizeMe/Pipeline/RecognitionPipelineRuntime.swift" \
    "$ROOT/RecognizeMe/Agent/AgentPermissionsAndLoginItem.swift" \
    "$ROOT/RecognizeMe/Agent/LockScreenCameraFeed.swift" \
    "$ROOT/RecognizeMe/Agent/LockScreenUnlockGate.swift" \
    "$ROOT/RecognizeMe/Agent/LockScreenPasswordInjector.swift" \
    "$ROOT/RecognizeMe/Agent/LockScreenUnlockAgent.swift" \
    "$ROOT/Tools/SharedTestSupport/InMemoryTestKeyStore.swift" \
    "$ROOT/Tools/SharedTestSupport/InMemoryKeychainBackend.swift" \
    "$ROOT/Tools/UnlockGateVerification/verify_unlock_gate.swift" \
    -o "$BIN"

echo "==> Running T1-T30 unlock-gate, reauth-clock, startup-policy, proximity, keychain & external-camera verification suite..."
"$BIN"
