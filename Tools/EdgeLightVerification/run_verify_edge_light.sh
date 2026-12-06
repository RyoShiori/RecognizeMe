#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the standalone Lock-Screen Edge Light verification suite (E1–E9) with -warnings-as-errors.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${1:-}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-edgelight-verify.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_edge_light"

echo "==> Compiling verify_edge_light (with -warnings-as-errors)..."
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
    -framework AppKit \
    -framework AVFoundation \
    -framework AudioToolbox \
    -framework CoreGraphics \
    -framework Foundation \
    -framework ImageIO \
    -framework QuartzCore \
    -framework SwiftUI \
    -framework UniformTypeIdentifiers \
    "$ROOT/RecognizeMeShared/SharedUtilities.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMeShared/UniformCubicBSpline.swift" \
    "$ROOT/RecognizeMeShared/FaceGlyphPaths.swift" \
    "$ROOT/RecognizeMe/Tutorial/CAPackageBridge.swift" \
    "$ROOT/RecognizeMe/Notch/NotchPanelShape.swift" \
    "$ROOT/RecognizeMe/LockScreen/SkyLightSpaceBridge.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSpaceManager.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSessionMonitor.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenNotchGeometry.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenAnimationEngine.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenIslandPanelController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightSpec.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightStateMachine.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightLayer.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightBrightnessController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightPanelController.swift" \
    "$ROOT/RecognizeMe/LockScreen/LAUIBreathingEngine.swift" \
    "$ROOT/RecognizeMe/LockScreen/LAUIShakeAnimationBuilder.swift" \
    "$ROOT/RecognizeMe/LockScreen/BiometricCarouselTiming.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSoundFeedback.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenCAGlyphViews.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenCAGlyphViews+Deterministic.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenIslandViews.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenIslandController.swift" \
    "$ROOT/Tools/EdgeLightVerification/verify_edge_light.swift" \
    -o "$BIN"

echo "==> Running E1–E9 Lock-Screen Edge Light verification suite..."
if [[ -n "$OUT_DIR" ]]; then
    "$BIN" "$OUT_DIR"
else
    "$BIN"
fi
