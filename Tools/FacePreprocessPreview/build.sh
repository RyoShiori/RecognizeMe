#!/bin/bash
# Builds the standalone FacePreprocessPreview.app into build/.
# Usage: Tools/FacePreprocessPreview/build.sh [--run]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT/build/FacePreprocessPreview.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

SDK="$(xcrun --show-sdk-path --sdk macosx)"

swiftc -O -parse-as-library \
  -sdk "$SDK" -target arm64-apple-macos15.0 \
  -o "$APP/Contents/MacOS/FacePreprocessPreview" \
  "$ROOT/Tools/FacePreprocessPreview/PreviewApp.swift" \
  "$ROOT/Tools/FacePreprocessPreview/SharedTypes.swift" \
  "$ROOT/RecognizeMe/Pipeline/Models/FaceImagePreprocessor.swift" \
  "$ROOT/RecognizeMe/Pipeline/Models/FaceAligner.swift" \
  "$ROOT/RecognizeMe/Pipeline/Models/FacePrintTypes.swift"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>FacePreprocessPreview</string>
    <key>CFBundleIdentifier</key>
    <string>ryo.RecognizeMe.FacePreprocessPreview</string>
    <key>CFBundleName</key>
    <string>Face Preprocess Preview</string>
    <key>CFBundleDisplayName</key>
    <string>Face Preprocess Preview</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSCameraUsageDescription</key>
    <string>FacePreprocessPreview shows how the live camera frame looks to the face recognition pipeline.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "Built: $APP"

if [[ "${1:-}" == "--run" ]]; then
    open "$APP"
fi
