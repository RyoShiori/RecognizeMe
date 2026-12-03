#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles verify_antispoof (with -warnings-as-errors) and executes T1-T5 when an OOD frames directory is supplied.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-antispoof-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_antispoof"

echo "==> Compiling verify_antispoof (with -warnings-as-errors)..."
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
    "$ROOT/RecognizeMe/Pipeline/Matching/IdentityMatcher.swift" \
    "$ROOT/RecognizeMe/Pipeline/Matching/DualVerdictCoordinator.swift" \
    "$ROOT/RecognizeMe/Pipeline/Sessions/AuthenticationSession.swift" \
    "$ROOT/Tools/SharedTestSupport/InMemoryTestKeyStore.swift" \
    "$ROOT/Tools/AntiSpoofVerification/verify_antispoof.swift" \
    -o "$BIN"

FRAMES_DIR="${1:-${MAC_OOD_FRAMES_DIR:-}}"
if [ -z "$FRAMES_DIR" ] || [ ! -d "$FRAMES_DIR" ]; then
    echo "verify_antispoof compiled cleanly (skipping live OOD frame inference; pass <mac_ood_frames_dir> or set MAC_OOD_FRAMES_DIR to run T1-T5)."
    exit 0
fi

APP_BUNDLE="${2:-$WORK_DIR/FakeBundles/RecognizeMe.app}"
PANE_BUNDLE="${3:-$WORK_DIR/FakeBundles/RecognizeMe.prefPane}"

if [ ! -d "$APP_BUNDLE/Contents/Resources/AntiSpoofLiveness.mlmodelc" ]; then
    mkdir -p "$APP_BUNDLE/Contents/Resources/Models" "$PANE_BUNDLE/Contents/Resources"
    cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>ryo.RecognizeMe.test</string></dict></plist>
PLIST
    cp "$APP_BUNDLE/Contents/Info.plist" "$PANE_BUNDLE/Contents/Info.plist"
    cp "$ROOT/Models/AntiSpoofLiveness/manifest.json" "$APP_BUNDLE/Contents/Resources/manifest.json"
    cp "$ROOT/Models/AntiSpoofLiveness/manifest.json" "$PANE_BUNDLE/Contents/Resources/manifest.json"
    cp "$ROOT/Resources/Models/calibration_lut.json" "$APP_BUNDLE/Contents/Resources/Models/calibration_lut.json"
    xcrun coremlcompiler compile "$ROOT/Models/AntiSpoofLiveness/AntiSpoofLiveness.mlpackage" "$APP_BUNDLE/Contents/Resources" >/dev/null
fi

echo "==> Running T1-T5 CoreML anti-spoofing verification suite on $FRAMES_DIR..."
"$BIN" "$APP_BUNDLE" "$PANE_BUNDLE" "$FRAMES_DIR"
