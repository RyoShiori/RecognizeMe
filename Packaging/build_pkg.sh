#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# RecognizeMe Unified PKG Builder
#
# Builds BOTH `RecognizeMe.app` and `RecognizeMe.prefPane` in Release mode, verifies strict
# version parity and signing consistency, attaches bilingual (zh-Hans / en) Light & Dark
# installer UI resources (Welcome, ReadMe, Component Licenses, Conclusion, Retina watermarks),
# and produces a single unified macOS installer package:
#   - `/Applications/RecognizeMe.app`
#   - `/Library/PreferencePanes/RecognizeMe.prefPane`
#
# Usage:
#   bash Packaging/build_pkg.sh [options]
#
# Options:
#   --version <ver>      Override MARKETING_VERSION (default: latest git v* release tag, else Xcode project setting)
#   --build <num>        Override CFBundleVersion / build number (default: timestamp YYYYMMDDHHMM)
#   --pkg-name <file>    Override output PKG filename (default: RecognizeMe-<version>.pkg)
#   --no-xcode-signing   Skip Xcode automatic signing during compile (auto-enabled when DEVELOPER_ID_APP is set)
#   --allow-adhoc        Permit fallback to ad-hoc signing (WARNING: resets TCC permissions & Keychain ACLs)
#   --keep-build-dir     Keep /tmp/recognizeme-pkg-build after build instead of auto-cleaning
#   --open               Open the resulting PKG in Installer.app after verification
#   --install            Install the resulting PKG directly via `sudo installer -pkg ... -target /`
#   -h, --help           Show this help message
#
# Optional distribution signing & notarization environment variables:
#   DEVELOPER_ID_APP="Developer ID Application: <Name> (<TEAMID>)"
#   DEVELOPER_ID_INSTALLER="Developer ID Installer: <Name> (<TEAMID>)"
#   DEVELOPER_ID_PROVISIONING_PROFILE="<path-to-Developer-ID-.provisionprofile>" # optional, enables Data Protection Keychain
#   NOTARY_PROFILE="<keychain-profile-created-with-notarytool-store-credentials>"
#   SIGNING_KEYCHAIN="<path-to-custom-keychain>"   # optional, e.g. temporary CI keychain
#   NOTARY_KEYCHAIN="<path-to-notary-keychain>"    # optional, defaults to SIGNING_KEYCHAIN
#
set -euo pipefail

usage() {
    sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
}

OVERRIDE_VERSION=""
OVERRIDE_BUILD=""
OVERRIDE_PKG_NAME=""
NO_XCODE_SIGNING=0
ALLOW_ADHOC=0
KEEP_BUILD_DIR=0
ACTION_OPEN=0
ACTION_INSTALL=0

while [ $# -gt 0 ]; do
    case "$1" in
        --version)
            [ $# -ge 2 ] || { echo "ERROR: --version requires a value." >&2; exit 2; }
            OVERRIDE_VERSION="$2"
            shift 2
            ;;
        --build)
            [ $# -ge 2 ] || { echo "ERROR: --build requires a value." >&2; exit 2; }
            OVERRIDE_BUILD="$2"
            shift 2
            ;;
        --pkg-name)
            [ $# -ge 2 ] || { echo "ERROR: --pkg-name requires a value." >&2; exit 2; }
            OVERRIDE_PKG_NAME="$2"
            shift 2
            ;;
        --no-xcode-signing)
            NO_XCODE_SIGNING=1
            shift
            ;;
        --allow-adhoc)
            ALLOW_ADHOC=1
            shift
            ;;
        --keep-build-dir)
            KEEP_BUILD_DIR=1
            shift
            ;;
        --open)
            ACTION_OPEN=1
            shift
            ;;
        --install)
            ACTION_INSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option '$1'. Run with --help for usage." >&2
            exit 2
            ;;
    esac
done

if [ -n "$OVERRIDE_VERSION" ] && [[ ! "$OVERRIDE_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "ERROR: --version must match numeric X.Y or X.Y.Z format: $OVERRIDE_VERSION" >&2
    exit 2
fi

if [ -n "$OVERRIDE_BUILD" ] && [[ ! "$OVERRIDE_BUILD" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "ERROR: --build must match numeric CFBundleVersion format: $OVERRIDE_BUILD" >&2
    exit 2
fi

if [ -n "$OVERRIDE_PKG_NAME" ]; then
    case "$OVERRIDE_PKG_NAME" in
        */*|*..*)
            echo "ERROR: --pkg-name must be a plain filename without path separators: $OVERRIDE_PKG_NAME" >&2
            exit 2
            ;;
        *.pkg)
            ;;
        *)
            echo "ERROR: --pkg-name must end with .pkg: $OVERRIDE_PKG_NAME" >&2
            exit 2
            ;;
    esac
fi

if [ "$ACTION_OPEN" -eq 1 ] && [ "$ACTION_INSTALL" -eq 1 ]; then
    echo "ERROR: --open and --install are mutually exclusive." >&2
    exit 2
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGING_DIR="$ROOT/Packaging"
RESOURCES_SRC="$PACKAGING_DIR/resources"

# Stage outside `~/Documents` (which may be iCloud FileProvider-backed and inject xattrs
# that break strict `codesign --verify` & notarization), using an unpredictable `0700` temp directory
# (`mktemp -d`) by default to prevent `/tmp` symlink / TOCTOU staging races (CWE-377).
if [ -n "${RECOGNIZEME_PKG_BUILD_DIR:-}" ]; then
    BUILD_ROOT="$RECOGNIZEME_PKG_BUILD_DIR"
    if [ -L "$BUILD_ROOT" ]; then
        echo "ERROR: Refusing symlinked RECOGNIZEME_PKG_BUILD_DIR: $BUILD_ROOT" >&2
        exit 1
    fi
    rm -rf "$BUILD_ROOT"
    mkdir -p -m 700 "$BUILD_ROOT"
else
    BUILD_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-pkg-build.XXXXXXXXXX")"
    chmod 700 "$BUILD_ROOT"
fi
DERIVED_DATA="$BUILD_ROOT/DerivedData"
STAGE_APP="$BUILD_ROOT/stage_app"
STAGE_PREFPANE="$BUILD_ROOT/stage_prefpane"
STAGE_RESOURCES="$BUILD_ROOT/installer_resources"
SCRIPTS_PRE="$BUILD_ROOT/scripts_pre"
SCRIPTS_POST="$BUILD_ROOT/scripts_post"
COMP_DIR="$BUILD_ROOT/components"
OUT_DIR="${RECOGNIZEME_PKG_OUT_DIR:-$ROOT/build}"

# Default build number uses local timestamp (YYYYMMDDHHMM) so every PKG cleanly triggers
# upgrade detection & SMAppService finalization without colliding on identical CFBundleVersion.
BUILD_NUM="${OVERRIDE_BUILD:-$(date +%Y%m%d%H%M)}"

# Resolve MARKETING_VERSION: explicit --version (used by GitHub Release CI) > latest git v* release tag > Xcode project default.
RESOLVED_VERSION="$OVERRIDE_VERSION"
VERSION_SOURCE="explicit --version"
if [ -z "$RESOLVED_VERSION" ]; then
    GIT_TAG="$(git -C "$ROOT" describe --tags --abbrev=0 --match '[vV][0-9]*' 2>/dev/null || true)"
    if [ -n "$GIT_TAG" ]; then
        TAG_VERSION_RAW="${GIT_TAG#[vV]}"
        if [[ "$TAG_VERSION_RAW" =~ ^([0-9]+\.[0-9]+(\.[0-9]+)?)([-+.][0-9A-Za-z.-]+)?$ ]]; then
            RESOLVED_VERSION="${BASH_REMATCH[1]}"
            VERSION_SOURCE="git tag $GIT_TAG"
        fi
    fi
fi
if [ -z "$RESOLVED_VERSION" ]; then
    VERSION_SOURCE="Xcode project default"
fi

cleanup_build_root() {
    if [ "$KEEP_BUILD_DIR" -eq 0 ] && [ -n "${BUILD_ROOT:-}" ] && [ -d "$BUILD_ROOT" ]; then
        rm -rf "$BUILD_ROOT"
    fi
}
trap cleanup_build_root EXIT

# Validate install script syntax & pinned AntiSpoofLiveness model SHA-256 upfront before compiling.
bash -n "$PACKAGING_DIR/scripts/preinstall"
bash -n "$PACKAGING_DIR/scripts/postinstall"
bash "$PACKAGING_DIR/verify_antispoof_model.sh"

mkdir -p "$DERIVED_DATA" "$STAGE_APP" "$STAGE_PREFPANE" "$STAGE_RESOURCES" "$SCRIPTS_PRE" "$SCRIPTS_POST" "$COMP_DIR" "$OUT_DIR"

XCODEBUILD_ARGS=(
  "CURRENT_PROJECT_VERSION=$BUILD_NUM"
)
if [ -n "$RESOLVED_VERSION" ]; then
    XCODEBUILD_ARGS+=("MARKETING_VERSION=$RESOLVED_VERSION")
fi
if [ "$NO_XCODE_SIGNING" -eq 1 ] || [ -n "${DEVELOPER_ID_APP:-}" ]; then
    XCODEBUILD_ARGS+=(
      "CODE_SIGNING_ALLOWED=NO"
      "CODE_SIGNING_REQUIRED=NO"
      "CODE_SIGN_IDENTITY="
    )
fi

run_xcodebuild() {
    local scheme="$1"
    local archs="$2"
    local log_file="$BUILD_ROOT/xcodebuild-${scheme}.log"
    if xcodebuild \
      -project "$ROOT/RecognizeMe.xcodeproj" \
      -scheme "$scheme" \
      -configuration Release \
      -destination "generic/platform=macOS" \
      -derivedDataPath "$DERIVED_DATA" \
      "ARCHS=$archs" \
      "${XCODEBUILD_ARGS[@]}" \
      build >"$log_file" 2>&1; then
        tail -n 10 "$log_file"
    else
        echo "ERROR: xcodebuild failed for scheme '$scheme'. Last 120 lines of build log:" >&2
        tail -n 120 "$log_file" >&2
        return 1
    fi
}

echo "==> [1/6] Building Release RecognizeMe.app & RecognizeMe.prefPane (version ${RESOLVED_VERSION:-project-default}, build $BUILD_NUM, source: $VERSION_SOURCE)..."
# RecognizeMe embeds Sparkle.xcframework (arm64 + x86_64; no arm64e slice), while
# RecognizeMeSettings does not link Sparkle and retains arm64 + arm64e pointer authentication.
run_xcodebuild RecognizeMe "arm64"
run_xcodebuild RecognizeMeSettings "arm64 arm64e"

APP_SRC="$DERIVED_DATA/Build/Products/Release/RecognizeMe.app"
PREFPANE_SRC="$DERIVED_DATA/Build/Products/Release/RecognizeMe.prefPane"

if [ ! -d "$APP_SRC" ]; then
    echo "ERROR: Built RecognizeMe.app not found at $APP_SRC" >&2
    exit 1
fi
if [ ! -d "$PREFPANE_SRC" ]; then
    echo "ERROR: Built RecognizeMe.prefPane not found at $PREFPANE_SRC" >&2
    exit 1
fi

echo "==> [2/6] Verifying version parity, minimum OS, & required prefPane Info.plist keys..."
APP_SHORT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_SRC/Contents/Info.plist")
APP_BUILD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_SRC/Contents/Info.plist")
APP_MIN_OS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$APP_SRC/Contents/Info.plist")
APP_ICON_NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconName" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
if [ -z "$APP_ICON_NAME" ]; then
    echo "ERROR: CFBundleIconName missing from RecognizeMe.app/Contents/Info.plist (check ASSETCATALOG_COMPILER_APPICON_NAME)" >&2
    exit 1
fi
APP_SU_FEED=$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
APP_SU_PUBKEY=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
APP_SU_AUTOCHECK=$(/usr/libexec/PlistBuddy -c "Print :SUEnableAutomaticChecks" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
APP_SU_INTERVAL=$(/usr/libexec/PlistBuddy -c "Print :SUScheduledCheckInterval" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
APP_SU_AUTODOWNLOAD=$(/usr/libexec/PlistBuddy -c "Print :SUAutomaticallyUpdate" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
APP_SU_SIGNED_FEED=$(/usr/libexec/PlistBuddy -c "Print :SURequireSignedFeed" "$APP_SRC/Contents/Info.plist" 2>/dev/null || true)
if [[ "$APP_SU_FEED" != https://* ]]; then
    echo "ERROR: SUFeedURL must be an https:// URL in RecognizeMe.app/Contents/Info.plist (got: '$APP_SU_FEED')" >&2
    exit 1
fi
if [ -z "$APP_SU_PUBKEY" ]; then
    echo "ERROR: SUPublicEDKey missing from RecognizeMe.app/Contents/Info.plist" >&2
    exit 1
fi
if [ "$APP_SU_AUTOCHECK" != "true" ] || [ "$APP_SU_AUTODOWNLOAD" != "true" ] || [ "$APP_SU_SIGNED_FEED" != "true" ] || [ "$APP_SU_INTERVAL" != "86400" ]; then
    echo "ERROR: Unexpected Sparkle Info.plist settings: autoCheck=$APP_SU_AUTOCHECK autoDownload=$APP_SU_AUTODOWNLOAD signedFeed=$APP_SU_SIGNED_FEED interval=$APP_SU_INTERVAL" >&2
    exit 1
fi
if [ ! -f "$APP_SRC/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" ]; then
    echo "ERROR: Embedded Sparkle.framework missing from $APP_SRC/Contents/Frameworks/" >&2
    exit 1
fi
PANE_SHORT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PREFPANE_SRC/Contents/Info.plist")
PANE_BUILD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PREFPANE_SRC/Contents/Info.plist")
PANE_PKG_TYPE=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$PREFPANE_SRC/Contents/Info.plist")
PANE_PRINCIPAL=$(/usr/libexec/PlistBuddy -c "Print :NSPrincipalClass" "$PREFPANE_SRC/Contents/Info.plist")
PANE_ICON=$(/usr/libexec/PlistBuddy -c "Print :NSPrefPaneIconFile" "$PREFPANE_SRC/Contents/Info.plist")
PANE_LABEL=$(/usr/libexec/PlistBuddy -c "Print :NSPrefPaneIconLabel" "$PREFPANE_SRC/Contents/Info.plist")

if [ "$APP_SHORT_VER" != "$PANE_SHORT_VER" ] || [ "$APP_BUILD_VER" != "$PANE_BUILD_VER" ]; then
    echo "ERROR: Version mismatch! App=${APP_SHORT_VER}(${APP_BUILD_VER}) vs PrefPane=${PANE_SHORT_VER}(${PANE_BUILD_VER})" >&2
    exit 1
fi
if [ -n "$RESOLVED_VERSION" ] && [ "$APP_SHORT_VER" != "$RESOLVED_VERSION" ]; then
    echo "ERROR: Built CFBundleShortVersionString '$APP_SHORT_VER' does not match resolved version '$RESOLVED_VERSION' ($VERSION_SOURCE)" >&2
    exit 1
fi
if [ "$APP_BUILD_VER" != "$BUILD_NUM" ]; then
    echo "ERROR: Built CFBundleVersion '$APP_BUILD_VER' does not match requested build '$BUILD_NUM'" >&2
    exit 1
fi
if [ "$PANE_PKG_TYPE" != "BNDL" ] || [ "$PANE_PRINCIPAL" != "RecognizeMePrefPane" ]; then
    echo "ERROR: Invalid prefPane Info.plist keys: type=$PANE_PKG_TYPE principal=$PANE_PRINCIPAL" >&2
    exit 1
fi
if /usr/libexec/PlistBuddy -c "Print :NSMainNibFile" "$PREFPANE_SRC/Contents/Info.plist" >/dev/null 2>&1; then
    echo "ERROR: NSMainNibFile must NOT be present in RecognizeMe.prefPane/Contents/Info.plist" >&2
    exit 1
fi
echo "    Version parity OK: ${APP_SHORT_VER} (${APP_BUILD_VER}) | minOS=${APP_MIN_OS} | BNDL | ${PANE_PRINCIPAL} | ${PANE_ICON} | ${PANE_LABEL}"

# Stage clean copies (strip Finder info / resource-fork detritus so strict codesign & notarization always pass)
ditto --norsrc --noextattr "$APP_SRC" "$STAGE_APP/RecognizeMe.app"
ditto --norsrc --noextattr "$PREFPANE_SRC" "$STAGE_PREFPANE/RecognizeMe.prefPane"
xattr -cr "$STAGE_APP/RecognizeMe.app" "$STAGE_PREFPANE/RecognizeMe.prefPane"

echo "==> [3/6] Code signing check & TCC/Keychain identity consistency guard..."
CODESIGN_KEYCHAIN_ARGS=()
if [ -n "${SIGNING_KEYCHAIN:-}" ]; then
    CODESIGN_KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN")
fi

# Preserve Xcode's merged entitlements (e.g. `com.apple.application-identifier` for Data Protection Keychain)
# whenever an embedded provisioning profile is present (or supplied via `DEVELOPER_ID_PROVISIONING_PROFILE`);
# otherwise use `RecognizeMe.entitlements` so `amfid` never rejects unprofiled builds.
APP_ENTITLEMENTS="$ROOT/RecognizeMe/RecognizeMe.entitlements"
if [ -n "${DEVELOPER_ID_PROVISIONING_PROFILE:-}" ]; then
    if [ ! -f "$DEVELOPER_ID_PROVISIONING_PROFILE" ]; then
        echo "ERROR: DEVELOPER_ID_PROVISIONING_PROFILE not found: $DEVELOPER_ID_PROVISIONING_PROFILE" >&2
        exit 1
    fi
    cp "$DEVELOPER_ID_PROVISIONING_PROFILE" "$STAGE_APP/RecognizeMe.app/Contents/embedded.provisionprofile"
    chmod 644 "$STAGE_APP/RecognizeMe.app/Contents/embedded.provisionprofile"
    PROFILE_PLIST="$BUILD_ROOT/profile-decoded.plist"
    MERGED_ENTITLEMENTS="$BUILD_ROOT/app-merged.entitlements"
    security cms -D -i "$DEVELOPER_ID_PROVISIONING_PROFILE" > "$PROFILE_PLIST"
    python3 - "$ROOT/RecognizeMe/RecognizeMe.entitlements" "$PROFILE_PLIST" "$MERGED_ENTITLEMENTS" <<'PY_ENT'
import plistlib, sys
base_path, prof_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(base_path, "rb") as f:
    merged = plistlib.load(f)
with open(prof_path, "rb") as f:
    prof_ent = plistlib.load(f).get("Entitlements", {})
for key in ("com.apple.application-identifier", "com.apple.developer.team-identifier", "keychain-access-groups"):
    if key in prof_ent:
        merged[key] = prof_ent[key]
with open(out_path, "wb") as f:
    plistlib.dump(merged, f)
PY_ENT
    APP_ENTITLEMENTS="$MERGED_ENTITLEMENTS"
    echo "    Embedded Developer ID provisioning profile (Data Protection Keychain enabled)."
elif [ -f "$STAGE_APP/RecognizeMe.app/Contents/embedded.provisionprofile" ]; then
    EXTRACTED_ENTITLEMENTS="$BUILD_ROOT/app-merged.entitlements"
    if codesign -d --entitlements :- "$APP_SRC" > "$EXTRACTED_ENTITLEMENTS" 2>/dev/null && [ -s "$EXTRACTED_ENTITLEMENTS" ]; then
        APP_ENTITLEMENTS="$EXTRACTED_ENTITLEMENTS"
    fi
fi

sign_sparkle_framework() {
    local sign_identity="$1"
    local mode="$2" # developer-id | apple-development | adhoc
    local sparkle_fw="$STAGE_APP/RecognizeMe.app/Contents/Frameworks/Sparkle.framework"
    local sparkle_ver="$sparkle_fw/Versions/B"
    if [ ! -d "$sparkle_ver" ]; then
        echo "ERROR: Sparkle.framework/Versions/B not found inside staged RecognizeMe.app" >&2
        exit 1
    fi

    local common_args=(--force --sign "$sign_identity")
    if [ "$mode" = "developer-id" ]; then
        common_args+=(--options runtime --timestamp)
        if [ "${#CODESIGN_KEYCHAIN_ARGS[@]}" -gt 0 ]; then
            common_args+=("${CODESIGN_KEYCHAIN_ARGS[@]}")
        fi
    elif [ "$mode" = "apple-development" ]; then
        common_args+=(--options runtime)
    fi

    # Sign Sparkle nested components strictly inside-out so Hardened Runtime, notarization,
    # and Sparkle's XPC Team ID check all pass cleanly.
    if [ -d "$sparkle_ver/XPCServices" ]; then
        for xpc in "$sparkle_ver/XPCServices/"*.xpc; do
            [ -d "$xpc" ] || continue
            codesign "${common_args[@]}" --preserve-metadata=entitlements "$xpc"
        done
    fi
    if [ -f "$sparkle_ver/Autoupdate" ]; then
        codesign "${common_args[@]}" "$sparkle_ver/Autoupdate"
    fi
    if [ -d "$sparkle_ver/Updater.app" ]; then
        codesign "${common_args[@]}" "$sparkle_ver/Updater.app"
    fi
    codesign "${common_args[@]}" "$sparkle_fw"
}

ACTIVE_SIGN_LABEL=""
if [ -n "${DEVELOPER_ID_APP:-}" ]; then
    ACTIVE_SIGN_LABEL="$DEVELOPER_ID_APP"
    echo "    Signing Sparkle.framework and bundles with Developer ID Application: $DEVELOPER_ID_APP"
    sign_sparkle_framework "$DEVELOPER_ID_APP" "developer-id"
    codesign --force --options runtime --timestamp \
      ${CODESIGN_KEYCHAIN_ARGS[@]+"${CODESIGN_KEYCHAIN_ARGS[@]}"} \
      --entitlements "$APP_ENTITLEMENTS" \
      --sign "$DEVELOPER_ID_APP" \
      "$STAGE_APP/RecognizeMe.app"
    codesign --force --options runtime --timestamp \
      ${CODESIGN_KEYCHAIN_ARGS[@]+"${CODESIGN_KEYCHAIN_ARGS[@]}"} \
      --sign "$DEVELOPER_ID_APP" \
      "$STAGE_PREFPANE/RecognizeMe.prefPane"
else
    LOCAL_SIGN_ID="$(codesign -dvv "$APP_SRC" 2>&1 | awk -F= '!f && /^Authority=Apple Development:/ {print $2; f=1}')"
    if [ -n "$LOCAL_SIGN_ID" ]; then
        ACTIVE_SIGN_LABEL="$LOCAL_SIGN_ID"
        echo "    Re-signing Sparkle.framework and detritus-free bundles with Xcode identity: $LOCAL_SIGN_ID"
        sign_sparkle_framework "$LOCAL_SIGN_ID" "apple-development"
        codesign --force --options runtime \
          --entitlements "$APP_ENTITLEMENTS" \
          --sign "$LOCAL_SIGN_ID" \
          "$STAGE_APP/RecognizeMe.app"
        codesign --force --options runtime \
          --sign "$LOCAL_SIGN_ID" \
          "$STAGE_PREFPANE/RecognizeMe.prefPane"
    elif [ "$ALLOW_ADHOC" -eq 1 ]; then
        ACTIVE_SIGN_LABEL="ad-hoc (--allow-adhoc)"
        echo "    WARNING: Falling back to ad-hoc signing (--allow-adhoc). Camera/Accessibility TCC & Keychain ACLs may need re-granting."
        sign_sparkle_framework "-" "adhoc"
        codesign --force --sign - \
          --entitlements "$ROOT/RecognizeMe/RecognizeMe.entitlements" \
          "$STAGE_APP/RecognizeMe.app"
        codesign --force --sign - \
          "$STAGE_PREFPANE/RecognizeMe.prefPane"
    else
        echo "ERROR: No stable signing identity found (neither DEVELOPER_ID_APP nor Apple Development)." >&2
        echo "       Refusing silent fallback to ad-hoc signing because it invalidates macOS TCC permissions and Keychain ACLs." >&2
        echo "       Configure Signing in Xcode, export DEVELOPER_ID_APP, or pass --allow-adhoc explicitly." >&2
        exit 1
    fi
fi
codesign --verify --deep --strict "$STAGE_APP/RecognizeMe.app"
codesign --verify --strict "$STAGE_APP/RecognizeMe.app/Contents/Frameworks/Sparkle.framework"
codesign --verify --strict "$STAGE_APP/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
codesign --verify --strict "$STAGE_APP/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"
codesign --verify --deep --strict "$STAGE_PREFPANE/RecognizeMe.prefPane"

if [ "$ACTIVE_SIGN_LABEL" != "ad-hoc (--allow-adhoc)" ]; then
    APP_TEAM_ID="$(codesign -dvv "$STAGE_APP/RecognizeMe.app" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
    SPARKLE_TEAM_ID="$(codesign -dvv "$STAGE_APP/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
    if [ -z "$APP_TEAM_ID" ] || [ "$APP_TEAM_ID" = "not set" ] || [ "$APP_TEAM_ID" != "$SPARKLE_TEAM_ID" ]; then
        echo "ERROR: Team ID mismatch between RecognizeMe.app ($APP_TEAM_ID) and Sparkle Autoupdate ($SPARKLE_TEAM_ID)." >&2
        exit 1
    fi
    echo "    Sparkle Team ID parity OK: $APP_TEAM_ID"
fi

echo "==> [4/6] Building non-relocatable component packages via pkgbuild (--compression latest)..."
cp "$PACKAGING_DIR/scripts/preinstall" "$SCRIPTS_PRE/preinstall"
chmod 755 "$SCRIPTS_PRE/preinstall"
cp "$PACKAGING_DIR/scripts/postinstall" "$SCRIPTS_POST/postinstall"
chmod 755 "$SCRIPTS_POST/postinstall"

# Explicit non-relocatable component plists so macOS Installer NEVER redirects bundles into DerivedData!
cat > "$COMP_DIR/app-components.plist" <<'EOF_APP_PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
	<dict>
		<key>BundleHasStrictIdentifier</key>
		<true/>
		<key>BundleIsRelocatable</key>
		<false/>
		<key>BundleIsVersionChecked</key>
		<true/>
		<key>BundleOverwriteAction</key>
		<string>upgrade</string>
		<key>RootRelativeBundlePath</key>
		<string>RecognizeMe.app</string>
	</dict>
</array>
</plist>
EOF_APP_PLIST

cat > "$COMP_DIR/prefpane-components.plist" <<'EOF_PANE_PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
	<dict>
		<key>BundleHasStrictIdentifier</key>
		<true/>
		<key>BundleIsRelocatable</key>
		<false/>
		<key>BundleIsVersionChecked</key>
		<true/>
		<key>BundleOverwriteAction</key>
		<string>upgrade</string>
		<key>RootRelativeBundlePath</key>
		<string>RecognizeMe.prefPane</string>
	</dict>
</array>
</plist>
EOF_PANE_PLIST

pkgbuild \
  --root "$STAGE_APP" \
  --component-plist "$COMP_DIR/app-components.plist" \
  --scripts "$SCRIPTS_PRE" \
  --compression latest \
  --min-os-version "$APP_MIN_OS" \
  --identifier "ryo.RecognizeMe.pkg.app" \
  --version "${APP_SHORT_VER}.${APP_BUILD_VER}" \
  --install-location "/Applications" \
  "$COMP_DIR/RecognizeMeApp.pkg"

pkgbuild \
  --root "$STAGE_PREFPANE" \
  --component-plist "$COMP_DIR/prefpane-components.plist" \
  --scripts "$SCRIPTS_POST" \
  --compression latest \
  --min-os-version "$APP_MIN_OS" \
  --identifier "ryo.RecognizeMe.pkg.prefpane" \
  --version "${PANE_SHORT_VER}.${PANE_BUILD_VER}" \
  --install-location "/Library/PreferencePanes" \
  "$COMP_DIR/RecognizeMePrefPane.pkg"

echo "==> [5/6] Staging bilingual installer resources & assembling unified PKG via productbuild..."
cp "$RESOURCES_SRC/background-light.tiff" "$STAGE_RESOURCES/background-light.tiff"
cp "$RESOURCES_SRC/background-dark.tiff" "$STAGE_RESOURCES/background-dark.tiff"
ditto --norsrc --noextattr "$RESOURCES_SRC/en.lproj" "$STAGE_RESOURCES/en.lproj"
ditto --norsrc --noextattr "$RESOURCES_SRC/zh-Hans.lproj" "$STAGE_RESOURCES/zh-Hans.lproj"
xattr -cr "$STAGE_RESOURCES"

DIST_XML="$COMP_DIR/distribution.xml"
sed \
  -e "s/__VERSION__/${APP_SHORT_VER}.${APP_BUILD_VER}/g" \
  -e "s/__MIN_OS_VERSION__/${APP_MIN_OS}/g" \
  "$PACKAGING_DIR/distribution.xml" > "$DIST_XML"

PKG_FILENAME="${OVERRIDE_PKG_NAME:-RecognizeMe-${APP_SHORT_VER}.pkg}"
FINAL_PKG="$OUT_DIR/$PKG_FILENAME"
rm -f "$FINAL_PKG"

PRODUCTBUILD_ARGS=(
  --distribution "$DIST_XML"
  --resources "$STAGE_RESOURCES"
  --package-path "$COMP_DIR"
)
if [ -n "${DEVELOPER_ID_INSTALLER:-}" ]; then
    echo "    Signing installer PKG with Developer ID Installer: $DEVELOPER_ID_INSTALLER"
    PRODUCTBUILD_ARGS+=(--sign "$DEVELOPER_ID_INSTALLER" --timestamp)
    if [ -n "${SIGNING_KEYCHAIN:-}" ]; then
        PRODUCTBUILD_ARGS+=(--keychain "$SIGNING_KEYCHAIN")
    fi
else
    echo "    Building unsigned local installer PKG (set DEVELOPER_ID_INSTALLER for signed distribution)."
fi

productbuild "${PRODUCTBUILD_ARGS[@]}" "$FINAL_PKG"

if [ -n "${DEVELOPER_ID_INSTALLER:-}" ]; then
    pkgutil --check-signature "$FINAL_PKG"
fi

echo "==> [6/6] Optional notarization & stapling + structural & localization verification..."
if [ -n "${NOTARY_PROFILE:-}" ]; then
    if [ -z "${DEVELOPER_ID_APP:-}" ] || [ -z "${DEVELOPER_ID_INSTALLER:-}" ]; then
        echo "ERROR: NOTARY_PROFILE requires both DEVELOPER_ID_APP and DEVELOPER_ID_INSTALLER to be set." >&2
        exit 1
    fi
    NOTARY_AUTH_ARGS=(--keychain-profile "$NOTARY_PROFILE")
    RESOLVED_NOTARY_KEYCHAIN="${NOTARY_KEYCHAIN:-${SIGNING_KEYCHAIN:-}}"
    if [ -n "$RESOLVED_NOTARY_KEYCHAIN" ]; then
        NOTARY_AUTH_ARGS+=(--keychain "$RESOLVED_NOTARY_KEYCHAIN")
    fi

    echo "    Submitting $FINAL_PKG to Apple notary service (profile: $NOTARY_PROFILE)..."
    NOTARY_PLIST="$BUILD_ROOT/notary-submit.plist"
    NOTARY_RC=0
    xcrun notarytool submit "$FINAL_PKG" "${NOTARY_AUTH_ARGS[@]}" --output-format plist --no-progress --wait >"$NOTARY_PLIST" || NOTARY_RC=$?

    NOTARY_ID="$(/usr/libexec/PlistBuddy -c "Print :id" "$NOTARY_PLIST" 2>/dev/null || true)"
    NOTARY_STATUS="$(/usr/libexec/PlistBuddy -c "Print :status" "$NOTARY_PLIST" 2>/dev/null || true)"
    echo "    Notary submission id=${NOTARY_ID:-unknown} status=${NOTARY_STATUS:-unknown}"

    if [ "$NOTARY_RC" -ne 0 ] || [ "$NOTARY_STATUS" != "Accepted" ]; then
        echo "ERROR: Apple notarization failed (exit=$NOTARY_RC, status=${NOTARY_STATUS:-unknown})." >&2
        cat "$NOTARY_PLIST" >&2 || true
        if [ -n "$NOTARY_ID" ]; then
            echo "    Fetching notarization log for submission $NOTARY_ID:" >&2
            xcrun notarytool log "$NOTARY_ID" "${NOTARY_AUTH_ARGS[@]}" >&2 || true
        fi
        exit 1
    fi

    xcrun stapler staple "$FINAL_PKG"
    xcrun stapler validate "$FINAL_PKG"
    spctl --assess --type install -vv "$FINAL_PKG"
else
    echo "    Notarization skipped (set DEVELOPER_ID_APP, DEVELOPER_ID_INSTALLER & NOTARY_PROFILE to enable)."
fi

# Structural verification via pkgutil --expand-full
EXPAND_DIR="$BUILD_ROOT/verify_expand"
rm -rf "$EXPAND_DIR"
pkgutil --expand-full "$FINAL_PKG" "$EXPAND_DIR"

test -d "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Assets.car"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/${APP_ICON_NAME}.icns"
test -d "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/AntiSpoofLiveness.mlmodelc"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/manifest.json"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Licenses/GPL-3.0.txt"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Licenses/AntiSpoofLiveness-LICENSE.txt"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Licenses/FacePrintArcFace-NOTICE.md"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Licenses/Sparkle-LICENSE.txt"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Licenses/NOTICE.md"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
test -d "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"
test -f "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/Models/LICENSE.md"
test ! -e "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/AntiSpoofLiveness_fp32.mlmodelc"
test ! -e "$EXPAND_DIR/RecognizeMeApp.pkg/Payload/RecognizeMe.app/Contents/Resources/AntiSpoofLiveness_fp32.mlpackage"
test -d "$EXPAND_DIR/RecognizeMePrefPane.pkg/Payload/RecognizeMe.prefPane"
test -f "$EXPAND_DIR/RecognizeMePrefPane.pkg/Payload/RecognizeMe.prefPane/Contents/Resources/manifest.json"
test -x "$EXPAND_DIR/RecognizeMeApp.pkg/Scripts/preinstall"
test -x "$EXPAND_DIR/RecognizeMePrefPane.pkg/Scripts/postinstall"
test -f "$EXPAND_DIR/RecognizeMePrefPane.pkg/Payload/RecognizeMe.prefPane/Contents/Resources/RecognizeMePrefPane.icns"

# Verify installer UI resources, backgrounds, localization, and substituted distribution XML
test -f "$EXPAND_DIR/Resources/background-light.tiff"
test -f "$EXPAND_DIR/Resources/background-dark.tiff"
for LANG_DIR in en.lproj zh-Hans.lproj; do
    for PAGE in welcome.html readme.html license.html conclusion.html Localizable.strings; do
        test -f "$EXPAND_DIR/Resources/$LANG_DIR/$PAGE"
    done
done
grep -q "pm_install_check" "$EXPAND_DIR/Distribution"
grep -q "os-version min=\"${APP_MIN_OS}\"" "$EXPAND_DIR/Distribution"
if grep -qE "__VERSION__|__MIN_OS_VERSION__" "$EXPAND_DIR/Distribution"; then
    echo "ERROR: Unsubstituted placeholder found in Distribution XML!" >&2
    exit 1
fi

PKG_SIZE=$(du -h "$FINAL_PKG" | awk '{print $1}')

echo ""
echo "================================================================"
echo "PKG_BUILD_AND_VERIFY_OK"
echo "  Installer : $FINAL_PKG ($PKG_SIZE)"
echo "  Version   : ${APP_SHORT_VER} (build ${APP_BUILD_VER}, minOS ${APP_MIN_OS})"
echo "  Signing   : $ACTIVE_SIGN_LABEL"
echo "  UI Pages  : Welcome + ReadMe + Component Licenses + Conclusion (zh-Hans / en)"
echo "  Payloads  : /Applications/RecognizeMe.app"
echo "              /Library/PreferencePanes/RecognizeMe.prefPane"
echo "================================================================"

if [ "$ACTION_OPEN" -eq 1 ]; then
    echo "==> Opening installer in Installer.app..."
    open "$FINAL_PKG"
elif [ "$ACTION_INSTALL" -eq 1 ]; then
    echo "==> Installing $FINAL_PKG to / via sudo installer..."
    sudo installer -pkg "$FINAL_PKG" -target /
fi
