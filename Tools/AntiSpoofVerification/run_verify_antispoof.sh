#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles verify_antispoof (with -warnings-as-errors) and executes T1-T5 when an OOD frames directory is supplied.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-antispoof-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_antispoof"

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN" app \
    "$ROOT/Tools/AntiSpoofVerification/verify_antispoof.swift"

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
# An optional fourth argument supplies the F1/F2 close-up regression fixtures.
"$BIN" "$APP_BUNDLE" "$PANE_BUNDLE" "$FRAMES_DIR" "${@:4}"
