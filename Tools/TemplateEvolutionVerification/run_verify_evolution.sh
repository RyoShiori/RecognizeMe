#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the TemplateVault v2 dynamic observation evolution verification suite (T0-T10).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-evolution-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_evolution"
RUN_DIR="$WORK_DIR/run"
mkdir -p "$RUN_DIR"

echo "==> Compiling verify_evolution (with -warnings-as-errors)..."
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
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMeShared/AntiSpoofModelManifest.swift" \
    "$ROOT/RecognizeMeShared/Localization.swift" \
    "$ROOT/RecognizeMeShared/FaceGlyphPaths.swift" \
    "$ROOT/RecognizeMeShared/UniformCubicBSpline.swift" \
    "$ROOT/RecognizeMe/FaceGlyph/FaceGlyphView.swift" \
    "$ROOT/RecognizeMe/Tutorial/TutorialLayoutConstants.swift" \
    "$ROOT/RecognizeMe/Tutorial/TutorialStrings.swift" \
    "$ROOT/RecognizeMe/Capture/CaptureModels.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/AmbientLightSensorReader.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCaptureTypes.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/PoseBucketClassifier.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/FacePrintTypes.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/FaceAligner.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/ArcFaceCoreMLProvider.swift" \
    "$ROOT/RecognizeMe/Pipeline/AntiSpoofing/AntiSpoofingSlot.swift" \
    "$ROOT/RecognizeMe/Pipeline/AntiSpoofing/AntiSpoofCoreMLProvider.swift" \
    "$ROOT/RecognizeMe/Pipeline/Calibration/ProbabilityCalibrator.swift" \
    "$ROOT/RecognizeMe/Pipeline/Boundary/AdjudicationBoundary.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/EscrowSecretVault.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/TemplateVault.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/TemplateEvolutionAlgorithms.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/UnlockAdjudicator.swift" \
    "$ROOT/Tools/SharedTestSupport/InMemoryTestKeyStore.swift" \
    "$ROOT/Tools/SharedTestSupport/InMemoryKeychainBackend.swift" \
    "$ROOT/Tools/TemplateEvolutionVerification/verify_evolution.swift" \
    -o "$BIN"

echo "==> Running TemplateVault v2 dynamic observation verification suite (T0-T10)..."
"$BIN" \
    "$RUN_DIR" \
    "$ROOT/Resources/Models/calibration_lut.json"
