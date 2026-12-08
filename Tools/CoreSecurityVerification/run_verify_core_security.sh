#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the core security & boundary regression suite (S1-S7).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-core-sec-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_core_security"

echo "==> Compiling verify_core_security (with -warnings-as-errors)..."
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
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSessionMonitor.swift" \
    "$ROOT/RecognizeMe/Tutorial/TutorialLayoutConstants.swift" \
    "$ROOT/RecognizeMe/Tutorial/TutorialStrings.swift" \
    "$ROOT/RecognizeMe/Tutorial/FullWidthPillButton.swift" \
    "$ROOT/RecognizeMe/FaceGlyph/FaceGlyphView.swift" \
    "$ROOT/RecognizeMe/Capture/CaptureModels.swift" \
    "$ROOT/RecognizeMe/Capture/AppStates/ExternalCameraConfirmationView.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/AmbientLightSensorReader.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCaptureTypes.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FaceCropExtractor.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/FeedbackArbiter.swift" \
    "$ROOT/RecognizeMe/Pipeline/Adjudication/ExternalCameraApprovalStore.swift" \
    "$ROOT/RecognizeMe/Capture/Engine/EnrollmentAuditLog.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/FacePrintTypes.swift" \
    "$ROOT/RecognizeMe/Pipeline/Models/FaceAligner.swift" \
    "$ROOT/RecognizeMe/Agent/DiagnosticLogExporter.swift" \
    "$ROOT/RecognizeMeShared/Localization.swift" \
    "$ROOT/RecognizeMeShared/FaceGlyphPaths.swift" \
    "$ROOT/RecognizeMeShared/UniformCubicBSpline.swift" \
    "$ROOT/Tools/SharedTestSupport/InMemoryKeychainBackend.swift" \
    "$ROOT/Tools/CoreSecurityVerification/verify_core_security.swift" \
    -o "$BIN"

echo "==> Running S1-S9 core security, external-camera & diagnostics verification suite..."
"$BIN" "$ROOT/RecognizeMeShared/Localizable.xcstrings"
