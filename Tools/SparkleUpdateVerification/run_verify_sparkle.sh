#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the Sparkle 2 verification suite (T1-T5) plus end-to-end
# EdDSA PKG & signed-appcast generation/tamper-rejection tests.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP_PATH="${1:-}"

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "Usage: $0 <path-to-built-RecognizeMe.app> [sparkle-bin-dir]" >&2
    exit 2
fi

SPARKLE_BIN_DIR="${2:-}"
FW_DIR="$APP_PATH/Contents/Frameworks"
if [ ! -d "$FW_DIR/Sparkle.framework" ]; then
    echo "ERROR: Sparkle.framework not found in $FW_DIR" >&2
    exit 1
fi

# Embedded `.app/Contents/Frameworks/Sparkle.framework` strips Headers/Modules during Xcode embedding;
# resolve the unstripped Sparkle.framework (sibling Build/Products dir or XCFramework slice) for compiling.
COMPILE_FW_DIR=""
SIBLING_PRODUCTS_DIR="$(cd "$APP_PATH/.." && pwd)"
if [ -d "$SIBLING_PRODUCTS_DIR/Sparkle.framework/Versions/B/Modules" ]; then
    COMPILE_FW_DIR="$SIBLING_PRODUCTS_DIR"
else
    XC_SLICE="$(find "$HOME/Library/Developer/Xcode/DerivedData" /tmp -path "*/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B/Modules" -type d 2>/dev/null | head -n 1 || true)"
    if [ -n "$XC_SLICE" ]; then
        COMPILE_FW_DIR="$(cd "$XC_SLICE/../../../.." && pwd)"
    fi
fi
if [ -z "$COMPILE_FW_DIR" ]; then
    echo "ERROR: Could not locate unstripped Sparkle.framework (with Modules/Headers) for compilation." >&2
    exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-sparkle-test.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_sparkle_update"

echo "==> Compiling verify_sparkle_update (with -warnings-as-errors)..."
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
    -F "$COMPILE_FW_DIR" \
    -framework Sparkle \
    -Xlinker -rpath -Xlinker "$FW_DIR" \
    "$ROOT/RecognizeMeShared/SharedUtilities.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSessionMonitor.swift" \
    "$ROOT/RecognizeMe/Agent/SparkleUpdateController.swift" \
    "$ROOT/Tools/SparkleUpdateVerification/verify_sparkle_update.swift" \
    -o "$BIN"

echo "==> Running T1-T5 Swift verification harness..."
"$BIN" "$APP_PATH" "$ROOT"

echo ""
echo "==> Running T6: End-to-end EdDSA PKG & signed appcast.xml generation + tamper rejection..."
PKG_V1="$WORK_DIR/RecognizeMe-1.0.1.pkg"
PKG_V2="$WORK_DIR/RecognizeMe-1.0.2.pkg"
printf 'mock-signed-pkg-v1.0.1-payload\n' > "$PKG_V1"
printf 'mock-signed-pkg-v1.0.2-payload\n' > "$PKG_V2"

EXPECTED_PUB_KEY="$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$ROOT/Packaging/RecognizeMe-Info.plist")"
APPCAST_ARGS=()
if [ -n "$SPARKLE_BIN_DIR" ] && [ -x "$SPARKLE_BIN_DIR/sign_update" ]; then
    APPCAST_ARGS+=(--sparkle-bin-dir "$SPARKLE_BIN_DIR")
    SIGN_UPDATE="$SPARKLE_BIN_DIR/sign_update"
else
    SIGN_UPDATE="$(find "$HOME/Library/Developer/Xcode/DerivedData" /tmp -path "*/artifacts/sparkle/Sparkle/bin/sign_update" -type f 2>/dev/null | head -n 1 || true)"
fi

APPCAST_V1="$WORK_DIR/appcast-v1.xml"
APPCAST_V2="$WORK_DIR/appcast-v2.xml"

bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_ARGS[@]+"${APPCAST_ARGS[@]}"} \
    --pkg "$PKG_V1" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.0.1/RecognizeMe-1.0.1.pkg" \
    --version "202612022101" \
    --short-version "1.0.1" \
    --min-os "15.0" \
    --release-notes-url "https://github.com/RyouDYFZ/RecognizeMe/releases/tag/v1.0.1" \
    --release-notes-markdown "$ROOT/Packaging/release-notes-first-signed-migration.md" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_V1"

grep -q 'sparkle:installationType="package"' "$APPCAST_V1"
grep -q '<sparkle:version>202612022101</sparkle:version>' "$APPCAST_V1"
grep -q 'sparkle-signatures:' "$APPCAST_V1"
grep -q '迁移须知' "$APPCAST_V1"

# Generate v1.0.2 preserving v1.0.1 item in appcast history.
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_ARGS[@]+"${APPCAST_ARGS[@]}"} \
    --pkg "$PKG_V2" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.0.2/RecognizeMe-1.0.2.pkg" \
    --version "202612022102" \
    --short-version "1.0.2" \
    --min-os "15.0" \
    --release-notes-url "https://github.com/RyouDYFZ/RecognizeMe/releases/tag/v1.0.2" \
    --previous-appcast "$APPCAST_V1" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_V2"

grep -q '<sparkle:version>202612022102</sparkle:version>' "$APPCAST_V2"
grep -q '<sparkle:version>202612022101</sparkle:version>' "$APPCAST_V2"

# Tamper tests: 1-byte mutation to PKG or appcast.xml MUST fail EdDSA verification!
if [ -n "$SIGN_UPDATE" ] && [ -x "$SIGN_UPDATE" ]; then
    SIG_V2="$(python3 -c 'import re, sys; m=re.search(r"sparkle:edSignature=\"([^\"]+)\"", open(sys.argv[1]).read()); print(m.group(1))' "$APPCAST_V2")"
    "$SIGN_UPDATE" --verify "$PKG_V2" "$SIG_V2"

    cp "$PKG_V2" "$WORK_DIR/tampered.pkg"
    printf 'X' >> "$WORK_DIR/tampered.pkg"
    if "$SIGN_UPDATE" --verify "$WORK_DIR/tampered.pkg" "$SIG_V2" >/dev/null 2>&1; then
        echo "FAIL: Tampered PKG unexpectedly passed EdDSA verification!" >&2
        exit 1
    fi

    sed 's/1\.0\.2/1.0.9/' "$APPCAST_V2" > "$WORK_DIR/tampered-appcast.xml"
    if "$SIGN_UPDATE" --verify "$WORK_DIR/tampered-appcast.xml" >/dev/null 2>&1; then
        echo "FAIL: Tampered appcast.xml unexpectedly passed EdDSA verification!" >&2
        exit 1
    fi
    echo "[PASS] T6: EdDSA PKG signing, signed appcast.xml history preservation, and 1-byte tamper rejection verified."
else
    echo "[WARN] sign_update binary not found locally for tamper check." >&2
    exit 1
fi
