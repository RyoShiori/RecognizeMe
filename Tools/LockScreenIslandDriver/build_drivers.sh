#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_ROOT="${1:-$ROOT/build/LockScreenDrivers}"
mkdir -p "$OUT_ROOT"

# Pick first Apple Development identity if available, else ad-hoc.
SIGN_ID=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development:/ {print $2; exit}')
if [[ -z "${SIGN_ID:-}" ]]; then
  SIGN_ID="-"
fi
echo "Using signing identity: $SIGN_ID"

SOURCES=(
  "$ROOT/RecognizeMe/Tutorial/CAPackageBridge.swift"
  "$ROOT/RecognizeMe/Notch/NotchPanelShape.swift"
  "$ROOT/RecognizeMeShared/SharedUtilities.swift"
  "$ROOT/RecognizeMeShared/Localization.swift"
  "$ROOT/RecognizeMeShared/UniformCubicBSpline.swift"
  "$ROOT/RecognizeMeShared/FaceGlyphPaths.swift"
  "$ROOT/RecognizeMe/LockScreen/SkyLightSpaceBridge.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenSpaceManager.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenSessionMonitor.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenNotchGeometry.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenAnimationEngine.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenIslandPanelController.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightSpec.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightStateMachine.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightLayer.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightBrightnessController.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenEdgeLightPanelController.swift"
  "$ROOT/RecognizeMe/LockScreen/LAUIBreathingEngine.swift"
  "$ROOT/RecognizeMe/LockScreen/LAUIShakeAnimationBuilder.swift"
  "$ROOT/RecognizeMe/LockScreen/BiometricCarouselTiming.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenSoundFeedback.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenCAGlyphViews.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenCAGlyphViews+Deterministic.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenIslandViews.swift"
  "$ROOT/RecognizeMe/LockScreen/LockScreenIslandController.swift"
  "$ROOT/Tools/LockScreenIslandDriver/main.swift"
)

ENTITLEMENTS="$OUT_ROOT/agent-nonsandbox.entitlements"
cat > "$ENTITLEMENTS" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <false/>
</dict>
</plist>
EOF

build_bundle() {
  local APP_NAME="$1"
  local BUNDLE_ID="$2"
  local EXTRA_FLAG="${3:-}"

  local APP_DIR="$OUT_ROOT/${APP_NAME}.app"
  local MACOS_DIR="$APP_DIR/Contents/MacOS"
  local RES_DIR="$APP_DIR/Contents/Resources"
  rm -rf "$APP_DIR"
  mkdir -p "$MACOS_DIR" "$RES_DIR"

  local SWIFT_FLAGS=(
    -O
    -DDEBUG
    -swift-version 6
    -default-isolation=MainActor
    -enable-upcoming-feature MemberImportVisibility
    -enable-upcoming-feature InferIsolatedConformances
    -enable-upcoming-feature NonisolatedNonsendingByDefault
    -target arm64-apple-macos15.0
    -framework AppKit
    -framework AVFoundation
    -framework AudioToolbox
    -framework CoreGraphics
    -framework CoreImage
    -framework Foundation
    -framework QuartzCore
    -framework SwiftUI
  )
  if [[ -n "$EXTRA_FLAG" ]]; then
    SWIFT_FLAGS+=("$EXTRA_FLAG")
  fi

  echo "Compiling $APP_NAME ($BUNDLE_ID)..."
  swiftc "${SWIFT_FLAGS[@]}" "${SOURCES[@]}" -o "$MACOS_DIR/$APP_NAME"

  cp -R "$ROOT/Resources/LockScreenCA" "$RES_DIR/LockScreenCA"
  mkdir -p "$RES_DIR/Sounds"
  cp -p "$ROOT/Resources/Sounds/unlock.caf" "$RES_DIR/Sounds/unlock.caf"

  cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

  xattr -cr "$APP_DIR"
  codesign --force --options runtime --strip-disallowed-xattrs --entitlements "$ENTITLEMENTS" --sign "$SIGN_ID" "$APP_DIR"
  echo "Built & signed: $APP_DIR"
}

build_bundle "LockScreenIslandDriver" "ryo.RecognizeMe.LockScreenIslandDriver" ""
build_bundle "LockScreenIsland-Space400" "ryo.RecognizeMe.Step0Space400" "-DLOCKSCREEN_STEP0_LEVEL_400"
build_bundle "LockScreenIsland-Space0" "ryo.RecognizeMe.Step0Space0" "-DLOCKSCREEN_STEP0_LEVEL_0"

echo "ALL_DRIVERS_BUILT_OK"
