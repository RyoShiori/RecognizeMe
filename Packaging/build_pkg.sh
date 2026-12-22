#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# RecognizeMe Unified PKG Builder
#
# Builds `RecognizeMe.app`, `RecognizeMe.prefPane`, and `RecognizeMe Settings.app` once as
# Universal binaries in Release mode, optionally thins staged bundles into architecture-specific
# variants (`universal` | `arm64` | `x86_64`) prior to signing, verifies strict 3-way version
# parity, exact Mach-O slices, and signing consistency, attaches bilingual (zh-Hans / en) Light &
# Dark installer UI resources (Welcome, ReadMe, Component Licenses, Conclusion, Retina watermarks),
# and produces a customizable macOS installer package:
#   - `/Applications/RecognizeMe.app` (required core agent)
#   - `/Library/PreferencePanes/RecognizeMe.prefPane` (Host A — selected by default)
#   - `/Applications/RecognizeMe Settings.app` (Host B — optional via Customize)
#
# Usage:
#   bash Packaging/build_pkg.sh [options]
#
# Options:
#   --stage <stage>      Run a specific pipeline stage instead of all stages:
#                          all (default) | build | sign | package | notarize | verify
#   --channel <chan>     Release channel: stable (default) | beta
#                          (beta compiles RecognizeMeBeta.icon and auto-generated beta prefPane icns)
#   --arch <variant>     Target installer architecture variant:
#                          universal (default: arm64+x86_64 app, arm64+arm64e+x86_64 settings)
#                          arm64     (Apple Silicon: arm64 app, arm64+arm64e settings)
#                          x86_64    (Intel: x86_64 app & settings)
#   --pkg <path>         Explicit path to an existing `.pkg` (for `--stage notarize` or `verify`)
#   --version <ver>      Override MARKETING_VERSION (stable: X.Y[.Z]; beta: X.Y[.Z]-beta.N)
#   --build <num>        Override CFBundleVersion / build number (default: timestamp YYYYMMDDHHMM)
#   --pkg-name <file>    Override output PKG filename (default: RecognizeMe-<version>-<arch>.pkg)
#   --write-icon-hashes <path>            Write reference icon SHA-256 values during `--stage build`
#   --ref-stable-app-icns-sha256 <hex>    Expected stable app `.icns` SHA-256 for cross-runner verify
#   --ref-beta-app-icns-sha256 <hex>      Expected beta app `.icns` SHA-256 for cross-runner verify
#   --ref-stable-prefpane-icns-sha256 <h> Expected stable prefPane `.icns` SHA-256 for cross-runner verify
#   --ref-beta-prefpane-icns-sha256 <h>   Expected beta prefPane `.icns` SHA-256 for cross-runner verify
#   --no-xcode-signing   Skip Xcode automatic signing during compile (auto-enabled when DEVELOPER_ID_APP is set)
#   --allow-adhoc        Permit fallback to ad-hoc signing (WARNING: resets TCC permissions & Keychain ACLs)
#   --keep-build-dir     Keep temporary build directory after build instead of auto-cleaning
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
    sed -n '2,49p' "$0" | sed 's/^# \{0,1\}//'
}

STAGE="all"
CHANNEL=""
ARCH_VARIANT="universal"
EXPLICIT_PKG_PATH=""
OVERRIDE_VERSION=""
OVERRIDE_BUILD=""
OVERRIDE_PKG_NAME=""
WRITE_ICON_HASHES_PATH=""
REF_STABLE_APP_ICNS_SHA256=""
REF_BETA_APP_ICNS_SHA256=""
REF_STABLE_PREFPANE_ICNS_SHA256=""
REF_BETA_PREFPANE_ICNS_SHA256=""
NO_XCODE_SIGNING=0
ALLOW_ADHOC=0
KEEP_BUILD_DIR=0
ACTION_OPEN=0
ACTION_INSTALL=0

while [ $# -gt 0 ]; do
    case "$1" in
        --stage)
            [ $# -ge 2 ] || { echo "ERROR: --stage requires a value." >&2; exit 2; }
            STAGE="$2"
            shift 2
            ;;
        --channel)
            [ $# -ge 2 ] || { echo "ERROR: --channel requires a value." >&2; exit 2; }
            CHANNEL="$2"
            shift 2
            ;;
        --arch)
            [ $# -ge 2 ] || { echo "ERROR: --arch requires a value." >&2; exit 2; }
            ARCH_VARIANT="$2"
            shift 2
            ;;
        --pkg)
            [ $# -ge 2 ] || { echo "ERROR: --pkg requires a value." >&2; exit 2; }
            EXPLICIT_PKG_PATH="$2"
            shift 2
            ;;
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
        --write-icon-hashes)
            [ $# -ge 2 ] || { echo "ERROR: --write-icon-hashes requires a value." >&2; exit 2; }
            WRITE_ICON_HASHES_PATH="$2"
            shift 2
            ;;
        --ref-stable-app-icns-sha256)
            [ $# -ge 2 ] || { echo "ERROR: --ref-stable-app-icns-sha256 requires a value." >&2; exit 2; }
            REF_STABLE_APP_ICNS_SHA256="$2"
            shift 2
            ;;
        --ref-beta-app-icns-sha256)
            [ $# -ge 2 ] || { echo "ERROR: --ref-beta-app-icns-sha256 requires a value." >&2; exit 2; }
            REF_BETA_APP_ICNS_SHA256="$2"
            shift 2
            ;;
        --ref-stable-prefpane-icns-sha256)
            [ $# -ge 2 ] || { echo "ERROR: --ref-stable-prefpane-icns-sha256 requires a value." >&2; exit 2; }
            REF_STABLE_PREFPANE_ICNS_SHA256="$2"
            shift 2
            ;;
        --ref-beta-prefpane-icns-sha256)
            [ $# -ge 2 ] || { echo "ERROR: --ref-beta-prefpane-icns-sha256 requires a value." >&2; exit 2; }
            REF_BETA_PREFPANE_ICNS_SHA256="$2"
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

case "$STAGE" in
    all|build|sign|package|notarize|verify)
        ;;
    *)
        echo "ERROR: Unknown --stage '$STAGE'. Expected one of: all, build, sign, package, notarize, verify." >&2
        exit 2
        ;;
esac

case "$ARCH_VARIANT" in
    universal)
        APP_EXPECTED_ARCHS=(arm64 x86_64)
        SETTINGS_EXPECTED_ARCHS=(arm64 arm64e x86_64)
        HOST_ARCHITECTURES="arm64,x86_64"
        ;;
    arm64)
        APP_EXPECTED_ARCHS=(arm64)
        SETTINGS_EXPECTED_ARCHS=(arm64 arm64e)
        HOST_ARCHITECTURES="arm64"
        ;;
    x86_64)
        APP_EXPECTED_ARCHS=(x86_64)
        SETTINGS_EXPECTED_ARCHS=(x86_64)
        HOST_ARCHITECTURES="x86_64"
        ;;
    *)
        echo "ERROR: Unknown --arch '$ARCH_VARIANT'. Expected one of: universal, arm64, x86_64." >&2
        exit 2
        ;;
esac

# Auto-infer channel when omitted based on `--version` suffix; default to `stable`.
if [ -z "$CHANNEL" ]; then
    if [[ "$OVERRIDE_VERSION" == *-beta.* ]]; then
        CHANNEL="beta"
    else
        CHANNEL="stable"
    fi
fi

case "$CHANNEL" in
    stable|beta)
        ;;
    *)
        echo "ERROR: Unknown --channel '$CHANNEL'. Expected one of: stable, beta." >&2
        exit 2
        ;;
esac

if [ -n "$OVERRIDE_VERSION" ]; then
    if [ "$CHANNEL" = "beta" ]; then
        if [[ ! "$OVERRIDE_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?-beta\.[0-9]+$ ]]; then
            echo "ERROR: Beta --version must match X.Y-beta.N or X.Y.Z-beta.N format: $OVERRIDE_VERSION" >&2
            exit 2
        fi
    else
        if [[ ! "$OVERRIDE_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
            echo "ERROR: Stable --version must match numeric X.Y or X.Y.Z format: $OVERRIDE_VERSION" >&2
            exit 2
        fi
    fi
fi

if [ "$CHANNEL" = "beta" ]; then
    EXPECTED_APP_ICON_NAME="RecognizeMeBeta"
    UNEXPECTED_APP_ICON_NAME="RecognizeMe"
else
    EXPECTED_APP_ICON_NAME="RecognizeMe"
    UNEXPECTED_APP_ICON_NAME="RecognizeMeBeta"
fi

if [ -n "$OVERRIDE_BUILD" ] && [[ ! "$OVERRIDE_BUILD" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "ERROR: --build must match numeric CFBundleVersion format: $OVERRIDE_BUILD" >&2
    exit 2
fi

normalize_sha256_arg() {
    local flag="$1"
    local val="$2"
    if [ -z "$val" ]; then
        return 0
    fi
    if [[ ! "$val" =~ ^[0-9a-fA-F]{64}$ ]]; then
        echo "ERROR: $flag must be a 64-character hex SHA-256 digest: $val" >&2
        exit 2
    fi
    printf '%s' "$val" | tr '[:upper:]' '[:lower:]'
}

REF_STABLE_APP_ICNS_SHA256="$(normalize_sha256_arg --ref-stable-app-icns-sha256 "$REF_STABLE_APP_ICNS_SHA256")"
REF_BETA_APP_ICNS_SHA256="$(normalize_sha256_arg --ref-beta-app-icns-sha256 "$REF_BETA_APP_ICNS_SHA256")"
REF_STABLE_PREFPANE_ICNS_SHA256="$(normalize_sha256_arg --ref-stable-prefpane-icns-sha256 "$REF_STABLE_PREFPANE_ICNS_SHA256")"
REF_BETA_PREFPANE_ICNS_SHA256="$(normalize_sha256_arg --ref-beta-prefpane-icns-sha256 "$REF_BETA_PREFPANE_ICNS_SHA256")"

if [ -n "$WRITE_ICON_HASHES_PATH" ] && [ -L "$WRITE_ICON_HASHES_PATH" ]; then
    echo "ERROR: Refusing symlink target for --write-icon-hashes: $WRITE_ICON_HASHES_PATH" >&2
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

if [ "$ACTION_OPEN" -eq 1 ] || [ "$ACTION_INSTALL" -eq 1 ]; then
    case "$STAGE" in
        build|sign)
            echo "ERROR: --open and --install require a packaged PKG (not valid with --stage $STAGE)." >&2
            exit 2
            ;;
    esac
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGING_DIR="$ROOT/Packaging"
RESOURCES_SRC="$PACKAGING_DIR/resources"
OUT_DIR="${RECOGNIZEME_PKG_OUT_DIR:-$ROOT/build}"

# Stage outside `~/Documents` (which may be iCloud FileProvider-backed and inject xattrs
# that break strict `codesign --verify` & notarization), using an unpredictable `0700` temp directory
# (`mktemp -d`) by default to prevent `/tmp` symlink / TOCTOU staging races (CWE-377).
CLEANUP_BUILD_ROOT=0
if [ -n "${RECOGNIZEME_PKG_BUILD_DIR:-}" ]; then
    BUILD_ROOT="$RECOGNIZEME_PKG_BUILD_DIR"
    if [ -L "$BUILD_ROOT" ]; then
        echo "ERROR: Refusing symlinked RECOGNIZEME_PKG_BUILD_DIR: $BUILD_ROOT" >&2
        exit 1
    fi
    case "$STAGE" in
        all|build)
            rm -rf "$BUILD_ROOT"
            mkdir -p -m 700 "$BUILD_ROOT"
            if [ "$STAGE" = "all" ] && [ "$KEEP_BUILD_DIR" -eq 0 ]; then
                CLEANUP_BUILD_ROOT=1
            fi
            ;;
        sign|package)
            if [ ! -d "$BUILD_ROOT" ]; then
                echo "ERROR: --stage $STAGE requires an existing RECOGNIZEME_PKG_BUILD_DIR containing staged bundles: $BUILD_ROOT" >&2
                exit 1
            fi
            ;;
        notarize|verify)
            mkdir -p -m 700 "$BUILD_ROOT"
            ;;
    esac
else
    case "$STAGE" in
        sign|package)
            echo "ERROR: --stage $STAGE requires RECOGNIZEME_PKG_BUILD_DIR pointing to staged bundles." >&2
            exit 2
            ;;
        all|build|notarize|verify)
            BUILD_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-pkg-build.XXXXXXXXXX")"
            chmod 700 "$BUILD_ROOT"
            if [ "$STAGE" != "build" ] && [ "$KEEP_BUILD_DIR" -eq 0 ]; then
                CLEANUP_BUILD_ROOT=1
            fi
            ;;
    esac
fi

DERIVED_DATA="$BUILD_ROOT/DerivedData"
STAGE_APP="$BUILD_ROOT/stage_app"
STAGE_PREFPANE="$BUILD_ROOT/stage_prefpane"
STAGE_SETTINGS_APP="$BUILD_ROOT/stage_settings_app"
STAGE_RESOURCES="$BUILD_ROOT/installer_resources"
SCRIPTS_APP="$BUILD_ROOT/scripts_app"
SCRIPTS_PREFPANE="$BUILD_ROOT/scripts_prefpane"
SCRIPTS_SETTINGS_APP="$BUILD_ROOT/scripts_settings_app"
COMP_DIR="$BUILD_ROOT/components"

APP_SRC="$DERIVED_DATA/Build/Products/Release/RecognizeMe.app"
PREFPANE_SRC="$DERIVED_DATA/Build/Products/Release/RecognizeMe.prefPane"
SETTINGS_APP_SRC="$DERIVED_DATA/Build/Products/Release/RecognizeMe Settings.app"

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
        if [ "$CHANNEL" = "beta" ] && [[ "$TAG_VERSION_RAW" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?-beta\.[0-9]+$ ]]; then
            RESOLVED_VERSION="$TAG_VERSION_RAW"
            VERSION_SOURCE="git tag $GIT_TAG"
        elif [[ "$TAG_VERSION_RAW" =~ ^([0-9]+\.[0-9]+(\.[0-9]+)?)([-+.][0-9A-Za-z.-]+)?$ ]]; then
            RESOLVED_VERSION="${BASH_REMATCH[1]}"
            if [ "$CHANNEL" = "beta" ]; then
                RESOLVED_VERSION="${RESOLVED_VERSION}-beta.1"
            fi
            VERSION_SOURCE="git tag $GIT_TAG"
        fi
    fi
fi
if [ -z "$RESOLVED_VERSION" ]; then
    VERSION_SOURCE="Xcode project default"
fi

cleanup_build_root() {
    if [ "$CLEANUP_BUILD_ROOT" -eq 1 ] && [ -n "${BUILD_ROOT:-}" ] && [ -d "$BUILD_ROOT" ]; then
        rm -rf "$BUILD_ROOT"
    fi
}
trap cleanup_build_root EXIT

# Shared state populated across stages (or reloaded from staged bundles / expanded PKG).
APP_SHORT_VER=""
APP_BUILD_VER=""
APP_MIN_OS=""
APP_ICON_NAME=""
PANE_SHORT_VER=""
PANE_BUILD_VER=""
SETTINGS_APP_SHORT_VER=""
SETTINGS_APP_BUILD_VER=""
SETTINGS_APP_ICON_NAME=""
ACTIVE_SIGN_LABEL=""
FINAL_PKG=""

verify_bundle_metadata() {
    local app_bundle="$1"
    local prefpane_bundle="$2"
    local settings_app_bundle="$3"
    local enforce_requested_version="${4:-0}"

    if [ ! -d "$app_bundle" ]; then
        echo "ERROR: RecognizeMe.app not found at $app_bundle" >&2
        exit 1
    fi
    if [ ! -d "$prefpane_bundle" ]; then
        echo "ERROR: RecognizeMe.prefPane not found at $prefpane_bundle" >&2
        exit 1
    fi
    if [ ! -d "$settings_app_bundle" ]; then
        echo "ERROR: RecognizeMe Settings.app not found at $settings_app_bundle" >&2
        exit 1
    fi

    APP_SHORT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app_bundle/Contents/Info.plist")
    APP_BUILD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$app_bundle/Contents/Info.plist")
    APP_MIN_OS=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$app_bundle/Contents/Info.plist")
    APP_ICON_NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconName" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    local app_icon_file
    app_icon_file=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    if [ "$APP_ICON_NAME" != "$EXPECTED_APP_ICON_NAME" ]; then
        echo "ERROR: RecognizeMe.app CFBundleIconName '$APP_ICON_NAME' != expected '$EXPECTED_APP_ICON_NAME' for channel '$CHANNEL'" >&2
        exit 1
    fi
    if [ "$app_icon_file" != "$EXPECTED_APP_ICON_NAME" ] && [ "$app_icon_file" != "${EXPECTED_APP_ICON_NAME}.icns" ]; then
        echo "ERROR: RecognizeMe.app CFBundleIconFile '$app_icon_file' != expected '$EXPECTED_APP_ICON_NAME' for channel '$CHANNEL'" >&2
        exit 1
    fi
    if [ "$CHANNEL" = "beta" ]; then
        if [[ ! "$APP_SHORT_VER" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?-beta\.[0-9]+$ ]]; then
            echo "ERROR: Beta bundle CFBundleShortVersionString must end with -beta.<N> (got: '$APP_SHORT_VER')" >&2
            exit 1
        fi
    else
        if [[ ! "$APP_SHORT_VER" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
            echo "ERROR: Stable bundle CFBundleShortVersionString must be numeric X.Y[.Z] without prerelease suffix (got: '$APP_SHORT_VER')" >&2
            exit 1
        fi
    fi

    local app_requires_native
    app_requires_native=$(/usr/libexec/PlistBuddy -c "Print :LSRequiresNativeExecution" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    if [ "$app_requires_native" != "true" ]; then
        echo "ERROR: RecognizeMe.app must set LSRequiresNativeExecution=true in Info.plist (got: '$app_requires_native')" >&2
        exit 1
    fi

    local app_su_feed app_su_pubkey app_su_autocheck app_su_interval app_su_autodownload app_su_signed_feed
    app_su_feed=$(/usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    app_su_pubkey=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    app_su_autocheck=$(/usr/libexec/PlistBuddy -c "Print :SUEnableAutomaticChecks" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    app_su_interval=$(/usr/libexec/PlistBuddy -c "Print :SUScheduledCheckInterval" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    app_su_autodownload=$(/usr/libexec/PlistBuddy -c "Print :SUAutomaticallyUpdate" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    app_su_signed_feed=$(/usr/libexec/PlistBuddy -c "Print :SURequireSignedFeed" "$app_bundle/Contents/Info.plist" 2>/dev/null || true)
    if [[ "$app_su_feed" != https://* ]]; then
        echo "ERROR: SUFeedURL must be an https:// URL in RecognizeMe.app/Contents/Info.plist (got: '$app_su_feed')" >&2
        exit 1
    fi
    if [ -z "$app_su_pubkey" ]; then
        echo "ERROR: SUPublicEDKey missing from RecognizeMe.app/Contents/Info.plist" >&2
        exit 1
    fi
    if [ "$app_su_autocheck" != "true" ] || [ "$app_su_autodownload" != "true" ] || [ "$app_su_signed_feed" != "true" ] || [ "$app_su_interval" != "86400" ]; then
        echo "ERROR: Unexpected Sparkle Info.plist settings: autoCheck=$app_su_autocheck autoDownload=$app_su_autodownload signedFeed=$app_su_signed_feed interval=$app_su_interval" >&2
        exit 1
    fi
    if [ ! -f "$app_bundle/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle" ]; then
        echo "ERROR: Embedded Sparkle.framework missing from $app_bundle/Contents/Frameworks/" >&2
        exit 1
    fi

    PANE_SHORT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$prefpane_bundle/Contents/Info.plist")
    PANE_BUILD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$prefpane_bundle/Contents/Info.plist")
    SETTINGS_APP_SHORT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$settings_app_bundle/Contents/Info.plist")
    SETTINGS_APP_BUILD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$settings_app_bundle/Contents/Info.plist")
    SETTINGS_APP_ICON_NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconName" "$settings_app_bundle/Contents/Info.plist" 2>/dev/null || true)

    local pane_pkg_type pane_principal pane_icon pane_label
    pane_pkg_type=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$prefpane_bundle/Contents/Info.plist")
    pane_principal=$(/usr/libexec/PlistBuddy -c "Print :NSPrincipalClass" "$prefpane_bundle/Contents/Info.plist")
    pane_icon=$(/usr/libexec/PlistBuddy -c "Print :NSPrefPaneIconFile" "$prefpane_bundle/Contents/Info.plist")
    pane_label=$(/usr/libexec/PlistBuddy -c "Print :NSPrefPaneIconLabel" "$prefpane_bundle/Contents/Info.plist")

    local settings_app_id settings_app_pkg_type settings_app_min_os
    settings_app_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$settings_app_bundle/Contents/Info.plist")
    settings_app_pkg_type=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$settings_app_bundle/Contents/Info.plist")
    settings_app_min_os=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$settings_app_bundle/Contents/Info.plist")

    if [ "$APP_SHORT_VER" != "$PANE_SHORT_VER" ] || [ "$APP_BUILD_VER" != "$PANE_BUILD_VER" ] \
       || [ "$APP_SHORT_VER" != "$SETTINGS_APP_SHORT_VER" ] || [ "$APP_BUILD_VER" != "$SETTINGS_APP_BUILD_VER" ]; then
        echo "ERROR: Version mismatch! App=${APP_SHORT_VER}(${APP_BUILD_VER}) vs PrefPane=${PANE_SHORT_VER}(${PANE_BUILD_VER}) vs SettingsApp=${SETTINGS_APP_SHORT_VER}(${SETTINGS_APP_BUILD_VER})" >&2
        exit 1
    fi
    if [ "$enforce_requested_version" -eq 1 ]; then
        if [ -n "$RESOLVED_VERSION" ] && [ "$APP_SHORT_VER" != "$RESOLVED_VERSION" ]; then
            echo "ERROR: Built CFBundleShortVersionString '$APP_SHORT_VER' does not match resolved version '$RESOLVED_VERSION' ($VERSION_SOURCE)" >&2
            exit 1
        fi
        if [ "$APP_BUILD_VER" != "$BUILD_NUM" ]; then
            echo "ERROR: Built CFBundleVersion '$APP_BUILD_VER' does not match requested build '$BUILD_NUM'" >&2
            exit 1
        fi
    else
        if [ -n "$OVERRIDE_VERSION" ] && [ "$APP_SHORT_VER" != "$OVERRIDE_VERSION" ]; then
            echo "ERROR: Bundle CFBundleShortVersionString '$APP_SHORT_VER' does not match --version '$OVERRIDE_VERSION'" >&2
            exit 1
        fi
        if [ -n "$OVERRIDE_BUILD" ] && [ "$APP_BUILD_VER" != "$OVERRIDE_BUILD" ]; then
            echo "ERROR: Bundle CFBundleVersion '$APP_BUILD_VER' does not match --build '$OVERRIDE_BUILD'" >&2
            exit 1
        fi
    fi
    if [ "$pane_pkg_type" != "BNDL" ] || [ "$pane_principal" != "RecognizeMePrefPane" ]; then
        echo "ERROR: Invalid prefPane Info.plist keys: type=$pane_pkg_type principal=$pane_principal" >&2
        exit 1
    fi
    if /usr/libexec/PlistBuddy -c "Print :NSMainNibFile" "$prefpane_bundle/Contents/Info.plist" >/dev/null 2>&1; then
        echo "ERROR: NSMainNibFile must NOT be present in RecognizeMe.prefPane/Contents/Info.plist" >&2
        exit 1
    fi
    if [ "$settings_app_id" != "ryo.RecognizeMe.settingsApp" ] || [ "$settings_app_pkg_type" != "APPL" ] || [ "$settings_app_min_os" != "$APP_MIN_OS" ]; then
        echo "ERROR: Invalid RecognizeMe Settings.app Info.plist keys: id=$settings_app_id type=$settings_app_pkg_type minOS=$settings_app_min_os" >&2
        exit 1
    fi
    if [ "$SETTINGS_APP_ICON_NAME" != "$EXPECTED_APP_ICON_NAME" ]; then
        echo "ERROR: RecognizeMe Settings.app CFBundleIconName '$SETTINGS_APP_ICON_NAME' != expected '$EXPECTED_APP_ICON_NAME' for channel '$CHANNEL'" >&2
        exit 1
    fi
    local settings_app_icon_file
    settings_app_icon_file=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$settings_app_bundle/Contents/Info.plist" 2>/dev/null || true)
    if [ "$settings_app_icon_file" != "$EXPECTED_APP_ICON_NAME" ] && [ "$settings_app_icon_file" != "${EXPECTED_APP_ICON_NAME}.icns" ]; then
        echo "ERROR: RecognizeMe Settings.app CFBundleIconFile '$settings_app_icon_file' != expected '$EXPECTED_APP_ICON_NAME' for channel '$CHANNEL'" >&2
        exit 1
    fi
    if /usr/libexec/PlistBuddy -c "Print :LSUIElement" "$settings_app_bundle/Contents/Info.plist" >/dev/null 2>&1; then
        echo "ERROR: LSUIElement must NOT be set on standalone RecognizeMe Settings.app" >&2
        exit 1
    fi
    if /usr/libexec/PlistBuddy -c "Print :SUFeedURL" "$settings_app_bundle/Contents/Info.plist" >/dev/null 2>&1 \
       || [ -d "$settings_app_bundle/Contents/Frameworks/Sparkle.framework" ]; then
        echo "ERROR: RecognizeMe Settings.app must delegate updates to RecognizeMe.app and never embed Sparkle" >&2
        exit 1
    fi
    if /usr/libexec/PlistBuddy -c "Print :NSCameraUsageDescription" "$settings_app_bundle/Contents/Info.plist" >/dev/null 2>&1; then
        echo "ERROR: RecognizeMe Settings.app must NOT declare NSCameraUsageDescription (camera access belongs exclusively to RecognizeMe.app)" >&2
        exit 1
    fi
    echo "    3-way version parity OK: ${APP_SHORT_VER} (${APP_BUILD_VER}) | channel=${CHANNEL} | icon=${APP_ICON_NAME} | minOS=${APP_MIN_OS} | BNDL:${pane_principal} | APPL:${settings_app_id}"
}

require_exact_archs() {
    local binary="$1"
    local label="$2"
    shift 2
    if [ ! -f "$binary" ]; then
        echo "ERROR: Binary not found for architecture check ($label): $binary" >&2
        exit 1
    fi
    local actual_sorted expected_sorted
    actual_sorted="$(lipo -archs "$binary" | tr ' ' '\n' | awk 'NF' | sort | paste -sd ' ' -)"
    expected_sorted="$(printf '%s\n' "$@" | sort | paste -sd ' ' -)"
    if [ "$actual_sorted" != "$expected_sorted" ]; then
        echo "ERROR: $label architecture slice mismatch (got: '$actual_sorted'; expected exact: '$expected_sorted')" >&2
        exit 1
    fi
}

verify_bundle_architectures() {
    local variant="$1"
    local app_bundle="$2"
    local prefpane_bundle="$3"
    local settings_app_bundle="$4"

    local variant_label=""
    local app_archs=()
    local settings_archs=()
    case "$variant" in
        universal)
            variant_label="Universal"
            app_archs=(arm64 x86_64)
            settings_archs=(arm64 arm64e x86_64)
            ;;
        arm64)
            variant_label="arm64"
            app_archs=(arm64)
            settings_archs=(arm64 arm64e)
            ;;
        x86_64)
            variant_label="x86_64"
            app_archs=(x86_64)
            settings_archs=(x86_64)
            ;;
        *)
            echo "ERROR: Unknown architecture variant '$variant' in verify_bundle_architectures." >&2
            exit 1
            ;;
    esac

    require_exact_archs "$app_bundle/Contents/MacOS/RecognizeMe" "RecognizeMe.app" "${app_archs[@]}"
    local sparkle_ver="$app_bundle/Contents/Frameworks/Sparkle.framework/Versions/B"
    local sparkle_rel sparkle_bin
    for sparkle_rel in \
        "Sparkle" \
        "Autoupdate" \
        "Updater.app/Contents/MacOS/Updater" \
        "XPCServices/Downloader.xpc/Contents/MacOS/Downloader" \
        "XPCServices/Installer.xpc/Contents/MacOS/Installer"; do
        sparkle_bin="$sparkle_ver/$sparkle_rel"
        if [ "$sparkle_rel" = "Sparkle" ] || [ -f "$sparkle_bin" ]; then
            require_exact_archs "$sparkle_bin" "Sparkle.framework/$sparkle_rel" "${app_archs[@]}"
        fi
    done
    require_exact_archs "$prefpane_bundle/Contents/MacOS/RecognizeMe" "RecognizeMe.prefPane" "${settings_archs[@]}"
    require_exact_archs "$settings_app_bundle/Contents/MacOS/RecognizeMe Settings" "RecognizeMe Settings.app" "${settings_archs[@]}"
    echo "    ${variant_label} architectures OK: App(${app_archs[*]}) | Sparkle(${app_archs[*]}) | PrefPane(${settings_archs[*]}) | SettingsApp(${settings_archs[*]})"
}

compute_reference_icon_hashes() {
    local source_prefpane_icns="$ROOT/RecognizeMeSettings/Resources/RecognizeMePrefPane.icns"
    if [ ! -f "$source_prefpane_icns" ]; then
        echo "ERROR: Source prefPane icon not found: $source_prefpane_icns" >&2
        exit 1
    fi
    if [ -z "$REF_STABLE_PREFPANE_ICNS_SHA256" ]; then
        REF_STABLE_PREFPANE_ICNS_SHA256="$(shasum -a 256 "$source_prefpane_icns" | awk '{print tolower($1)}')"
    fi

    if [ -z "$REF_STABLE_APP_ICNS_SHA256" ] || [ -z "$REF_BETA_APP_ICNS_SHA256" ]; then
        local ref_dir="$BUILD_ROOT/ref_icons"
        rm -rf "$ref_dir"
        mkdir -p "$ref_dir/stable" "$ref_dir/beta"

        if [ -z "$REF_STABLE_APP_ICNS_SHA256" ]; then
            xcrun actool \
              --output-format human-readable-text \
              --app-icon RecognizeMe \
              --accent-color AccentColor \
              --enable-on-demand-resources NO \
              --development-region en \
              --target-device mac \
              --minimum-deployment-target "${APP_MIN_OS:-15.0}" \
              --platform macosx \
              --compile "$ref_dir/stable" \
              --output-partial-info-plist "$ref_dir/stable.plist" \
              "$ROOT/RecognizeMe/Assets.xcassets" \
              "$ROOT/RecognizeMe/RecognizeMe.icon" >/dev/null
            REF_STABLE_APP_ICNS_SHA256="$(shasum -a 256 "$ref_dir/stable/RecognizeMe.icns" | awk '{print tolower($1)}')"
        fi

        if [ -z "$REF_BETA_APP_ICNS_SHA256" ]; then
            xcrun actool \
              --output-format human-readable-text \
              --app-icon RecognizeMeBeta \
              --accent-color AccentColor \
              --enable-on-demand-resources NO \
              --development-region en \
              --target-device mac \
              --minimum-deployment-target "${APP_MIN_OS:-15.0}" \
              --platform macosx \
              --compile "$ref_dir/beta" \
              --output-partial-info-plist "$ref_dir/beta.plist" \
              "$ROOT/RecognizeMe/Assets.xcassets" \
              "$ROOT/RecognizeMe/RecognizeMeBeta.icon" >/dev/null
            REF_BETA_APP_ICNS_SHA256="$(shasum -a 256 "$ref_dir/beta/RecognizeMeBeta.icns" | awk '{print tolower($1)}')"
        fi
    fi

    if [ "$REF_STABLE_APP_ICNS_SHA256" = "$REF_BETA_APP_ICNS_SHA256" ]; then
        echo "ERROR: Reference stable and beta app icons unexpectedly have identical SHA-256 ($REF_STABLE_APP_ICNS_SHA256)." >&2
        exit 1
    fi
}

verify_assets_car_icon_channel() {
    local bundle_path="$1"
    local car_path="$bundle_path/Contents/Resources/Assets.car"
    test -f "$car_path" || { echo "ERROR: Missing compiled Assets.car in $bundle_path" >&2; exit 1; }
    python3 - "$car_path" "$EXPECTED_APP_ICON_NAME" "$UNEXPECTED_APP_ICON_NAME" "$CHANNEL" <<'PY_CAR'
import json, subprocess, sys
car_path, expected, unexpected, channel = sys.argv[1:]
raw = subprocess.check_output(["xcrun", "assetutil", "--info", car_path], text=True)
entries = [it for it in json.loads(raw) if isinstance(it, dict)]
has_expected_stack = any(
    it.get("AssetType") == "IconImageStack" and it.get("Name") == expected
    for it in entries
)
if not has_expected_stack:
    raise SystemExit(f"ERROR: Assets.car ({car_path}) missing IconImageStack '{expected}' for channel '{channel}'.")
leaked = sorted({
    f"{it.get('AssetType')}:{it.get('Name')}"
    for it in entries
    if isinstance(it.get("Name"), str) and (it["Name"] == unexpected or it["Name"].startswith(unexpected + "/"))
})
if leaked:
    raise SystemExit(
        f"ERROR: Assets.car ({car_path}) leaked cross-channel icon entries for '{unexpected}' in channel '{channel}': {leaked}"
    )
PY_CAR
}

verify_bundle_icons() {
    local app_bundle="$1"
    local prefpane_bundle="$2"
    local settings_app_bundle="$3"

    compute_reference_icon_hashes
    verify_assets_car_icon_channel "$app_bundle"
    verify_assets_car_icon_channel "$settings_app_bundle"

    local app_icns="$app_bundle/Contents/Resources/${EXPECTED_APP_ICON_NAME}.icns"
    local settings_app_icns="$settings_app_bundle/Contents/Resources/${EXPECTED_APP_ICON_NAME}.icns"
    local prefpane_icns="$prefpane_bundle/Contents/Resources/RecognizeMePrefPane.icns"

    test -f "$app_icns" || { echo "ERROR: Missing expected app icon $app_icns" >&2; exit 1; }
    test -f "$settings_app_icns" || { echo "ERROR: Missing expected Settings app icon $settings_app_icns" >&2; exit 1; }
    test -f "$prefpane_icns" || { echo "ERROR: Missing expected prefPane icon $prefpane_icns" >&2; exit 1; }
    test ! -e "$app_bundle/Contents/Resources/${UNEXPECTED_APP_ICON_NAME}.icns" || {
        echo "ERROR: Unexpected cross-channel icon ${UNEXPECTED_APP_ICON_NAME}.icns present in $app_bundle" >&2
        exit 1
    }
    test ! -e "$settings_app_bundle/Contents/Resources/${UNEXPECTED_APP_ICON_NAME}.icns" || {
        echo "ERROR: Unexpected cross-channel icon ${UNEXPECTED_APP_ICON_NAME}.icns present in $settings_app_bundle" >&2
        exit 1
    }

    local app_icns_sha settings_app_icns_sha prefpane_icns_sha
    app_icns_sha="$(shasum -a 256 "$app_icns" | awk '{print tolower($1)}')"
    settings_app_icns_sha="$(shasum -a 256 "$settings_app_icns" | awk '{print tolower($1)}')"
    prefpane_icns_sha="$(shasum -a 256 "$prefpane_icns" | awk '{print tolower($1)}')"

    if [ "$app_icns_sha" != "$settings_app_icns_sha" ]; then
        echo "ERROR: App icon hash ($app_icns_sha) != Settings app icon hash ($settings_app_icns_sha)" >&2
        exit 1
    fi

    if [ "$CHANNEL" = "stable" ]; then
        if [ "$app_icns_sha" != "$REF_STABLE_APP_ICNS_SHA256" ]; then
            echo "ERROR: Stable app icon SHA-256 mismatch! Got $app_icns_sha, expected source RecognizeMe.icon hash $REF_STABLE_APP_ICNS_SHA256" >&2
            exit 1
        fi
        if [ "$prefpane_icns_sha" != "$REF_STABLE_PREFPANE_ICNS_SHA256" ]; then
            echo "ERROR: Stable prefPane icon SHA-256 mismatch! Got $prefpane_icns_sha, expected source RecognizeMePrefPane.icns hash $REF_STABLE_PREFPANE_ICNS_SHA256" >&2
            exit 1
        fi
        echo "    Stable icon integrity OK (exact SHA-256 match with source RecognizeMe.icon & RecognizeMePrefPane.icns)."
    else
        if [ "$app_icns_sha" = "$REF_STABLE_APP_ICNS_SHA256" ]; then
            echo "ERROR: Beta app icon SHA-256 unexpectedly equals stable source icon ($REF_STABLE_APP_ICNS_SHA256)!" >&2
            exit 1
        fi
        if [ "$app_icns_sha" != "$REF_BETA_APP_ICNS_SHA256" ]; then
            echo "ERROR: Beta app icon SHA-256 mismatch! Got $app_icns_sha, expected RecognizeMeBeta.icon hash $REF_BETA_APP_ICNS_SHA256" >&2
            exit 1
        fi
        if [ "$prefpane_icns_sha" = "$REF_STABLE_PREFPANE_ICNS_SHA256" ]; then
            echo "ERROR: Beta prefPane icon SHA-256 unexpectedly equals stable source RecognizeMePrefPane.icns!" >&2
            exit 1
        fi
        if [ -n "$REF_BETA_PREFPANE_ICNS_SHA256" ] && [ "$prefpane_icns_sha" != "$REF_BETA_PREFPANE_ICNS_SHA256" ]; then
            echo "ERROR: Beta prefPane icon SHA-256 mismatch! Got $prefpane_icns_sha, expected $REF_BETA_PREFPANE_ICNS_SHA256" >&2
            exit 1
        fi
        if [ -z "$REF_BETA_PREFPANE_ICNS_SHA256" ]; then
            REF_BETA_PREFPANE_ICNS_SHA256="$prefpane_icns_sha"
        fi
        local iconset_check="$BUILD_ROOT/verify_beta_prefpane.iconset"
        rm -rf "$iconset_check"
        iconutil -c iconset "$prefpane_icns" -o "$iconset_check"
        local icon_file
        for icon_file in icon_16x16.png icon_16x16@2x.png icon_32x32.png icon_32x32@2x.png icon_128x128.png icon_128x128@2x.png icon_256x256.png; do
            test -s "$iconset_check/$icon_file" || {
                echo "ERROR: Beta RecognizeMePrefPane.icns missing required size $icon_file" >&2
                exit 1
            }
        done
        rm -rf "$iconset_check"
        echo "    Beta icon integrity OK (RecognizeMeBeta.icon across App + SettingsApp + auto-generated multi-size PrefPane icns; all differ from stable)."
    fi
}

resolve_final_pkg_path() {
    if [ -n "$EXPLICIT_PKG_PATH" ]; then
        FINAL_PKG="$EXPLICIT_PKG_PATH"
    elif [ -n "$OVERRIDE_PKG_NAME" ]; then
        FINAL_PKG="$OUT_DIR/$OVERRIDE_PKG_NAME"
    elif [ -n "$APP_SHORT_VER" ]; then
        FINAL_PKG="$OUT_DIR/RecognizeMe-${APP_SHORT_VER}-${ARCH_VARIANT}.pkg"
    elif [ -n "$RESOLVED_VERSION" ]; then
        FINAL_PKG="$OUT_DIR/RecognizeMe-${RESOLVED_VERSION}-${ARCH_VARIANT}.pkg"
    else
        echo "ERROR: Could not determine PKG path. Pass --pkg <path> or --pkg-name <filename>." >&2
        exit 2
    fi
}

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

validate_install_scripts() {
    local comp hook script
    for comp in app prefpane settingsapp; do
        for hook in preinstall postinstall; do
            script="$PACKAGING_DIR/scripts/$comp/$hook"
            if [ ! -f "$script" ]; then
                echo "ERROR: Missing installer script: $script" >&2
                exit 1
            fi
            bash -n "$script"
        done
    done
}

stage_build() {
    # Validate install script syntax & pinned AntiSpoofLiveness model SHA-256 upfront before compiling.
    validate_install_scripts
    bash "$PACKAGING_DIR/verify_antispoof_model.sh"

    mkdir -p "$DERIVED_DATA" "$STAGE_APP" "$STAGE_PREFPANE" "$STAGE_SETTINGS_APP"

    XCODEBUILD_ARGS=(
      "CURRENT_PROJECT_VERSION=$BUILD_NUM"
      "ASSETCATALOG_COMPILER_APPICON_NAME=$EXPECTED_APP_ICON_NAME"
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

    echo "==> [1/6] Building Release Universal RecognizeMe.app, RecognizeMe.prefPane, & RecognizeMe Settings.app (channel $CHANNEL, target arch $ARCH_VARIANT, icon $EXPECTED_APP_ICON_NAME, version ${RESOLVED_VERSION:-project-default}, build $BUILD_NUM, source: $VERSION_SOURCE)..."
    # Compile once as Universal binaries (`arm64 + x86_64` for RecognizeMe.app / Sparkle;
    # `arm64 + arm64e + x86_64` for both settings hosts, keeping arm64e pointer authentication on
    # Apple Silicon). Thin variants (`--arch arm64` / `--arch x86_64`) are derived via `ditto --arch`
    # prior to signing so all three installer variants share identical compiled code.
    run_xcodebuild RecognizeMe "arm64 x86_64"
    run_xcodebuild RecognizeMeSettings "arm64 arm64e x86_64"
    run_xcodebuild RecognizeMeSettingsApp "arm64 arm64e x86_64"

    echo "==> [2/6] Verifying 3-way version parity, Universal architectures, minimum OS, compiled localizations, & required bundle Info.plist keys..."
    verify_bundle_metadata "$APP_SRC" "$PREFPANE_SRC" "$SETTINGS_APP_SRC" 1
    verify_bundle_architectures universal "$APP_SRC" "$PREFPANE_SRC" "$SETTINGS_APP_SRC"
    python3 "$ROOT/Tools/verify_localization.py" \
      --skip-source-checks \
      --verify-bundle "$APP_SRC" \
      --verify-bundle "$PREFPANE_SRC" \
      --verify-bundle "$SETTINGS_APP_SRC" \
      --runtime-check

    # Stage clean copies (strip Finder info / resource-fork detritus so strict codesign & notarization always pass)
    rm -rf "$STAGE_APP/RecognizeMe.app" "$STAGE_PREFPANE/RecognizeMe.prefPane" "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"
    ditto --norsrc --noextattr "$APP_SRC" "$STAGE_APP/RecognizeMe.app"
    ditto --norsrc --noextattr "$PREFPANE_SRC" "$STAGE_PREFPANE/RecognizeMe.prefPane"
    ditto --norsrc --noextattr "$SETTINGS_APP_SRC" "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    if [ "$CHANNEL" = "beta" ]; then
        echo "==> Generating beta RecognizeMePrefPane.icns from compiled RecognizeMeBeta.icon..."
        swift "$PACKAGING_DIR/generate_prefpane_icns.swift" \
          --app-bundle "$STAGE_APP/RecognizeMe.app" \
          --icon-name "$EXPECTED_APP_ICON_NAME" \
          --output "$STAGE_PREFPANE/RecognizeMe.prefPane/Contents/Resources/RecognizeMePrefPane.icns"
    fi

    xattr -cr "$STAGE_APP/RecognizeMe.app" "$STAGE_PREFPANE/RecognizeMe.prefPane" "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    verify_bundle_icons \
      "$STAGE_APP/RecognizeMe.app" \
      "$STAGE_PREFPANE/RecognizeMe.prefPane" \
      "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    if [ -n "$WRITE_ICON_HASHES_PATH" ]; then
        mkdir -p "$(dirname "$WRITE_ICON_HASHES_PATH")"
        cat > "$WRITE_ICON_HASHES_PATH" <<EOF_HASHES
REF_STABLE_APP_ICNS_SHA256=$REF_STABLE_APP_ICNS_SHA256
REF_BETA_APP_ICNS_SHA256=$REF_BETA_APP_ICNS_SHA256
REF_STABLE_PREFPANE_ICNS_SHA256=$REF_STABLE_PREFPANE_ICNS_SHA256
REF_BETA_PREFPANE_ICNS_SHA256=$REF_BETA_PREFPANE_ICNS_SHA256
EOF_HASHES
    fi

    echo "    Staged clean bundles under $BUILD_ROOT"
}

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

thin_bundle_in_place() {
    local src="$1"
    shift
    local tmp="${src}.thin.$$"
    rm -rf "$tmp"
    ditto --norsrc --noextattr "$@" "$src" "$tmp"
    rm -rf "$src"
    mv "$tmp" "$src"
    xattr -cr "$src"
}

thin_staged_bundles_for_variant() {
    if [ "$ARCH_VARIANT" = "universal" ]; then
        return 0
    fi
    echo "    Thinning staged bundles for architecture variant '$ARCH_VARIANT' via ditto --arch..."
    local app_ditto_args=()
    local settings_ditto_args=()
    local a
    for a in "${APP_EXPECTED_ARCHS[@]}"; do
        app_ditto_args+=(--arch "$a")
    done
    for a in "${SETTINGS_EXPECTED_ARCHS[@]}"; do
        settings_ditto_args+=(--arch "$a")
    done
    thin_bundle_in_place "$STAGE_APP/RecognizeMe.app" "${app_ditto_args[@]}"
    thin_bundle_in_place "$STAGE_PREFPANE/RecognizeMe.prefPane" "${settings_ditto_args[@]}"
    thin_bundle_in_place "$STAGE_SETTINGS_APP/RecognizeMe Settings.app" "${settings_ditto_args[@]}"
}

stage_sign() {
    echo "==> [3/6] Code signing check & TCC/Keychain identity consistency guard (arch: $ARCH_VARIANT)..."
    if [ ! -d "$STAGE_APP/RecognizeMe.app" ] || [ ! -d "$STAGE_PREFPANE/RecognizeMe.prefPane" ] || [ ! -d "$STAGE_SETTINGS_APP/RecognizeMe Settings.app" ]; then
        echo "ERROR: Staged bundles not found under $STAGE_APP / $STAGE_PREFPANE / $STAGE_SETTINGS_APP. Run --stage build first." >&2
        exit 1
    fi
    thin_staged_bundles_for_variant
    xattr -cr "$STAGE_APP/RecognizeMe.app" "$STAGE_PREFPANE/RecognizeMe.prefPane" "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    CODESIGN_KEYCHAIN_ARGS=()
    if [ -n "${SIGNING_KEYCHAIN:-}" ]; then
        CODESIGN_KEYCHAIN_ARGS=(--keychain "$SIGNING_KEYCHAIN")
    fi

    local inspect_app_path="$APP_SRC"
    if [ ! -d "$inspect_app_path" ]; then
        inspect_app_path="$STAGE_APP/RecognizeMe.app"
    fi

    # Preserve Xcode's merged entitlements (e.g. `com.apple.application-identifier` for Data Protection Keychain)
    # whenever an embedded provisioning profile is present (or supplied via `DEVELOPER_ID_PROVISIONING_PROFILE`);
    # otherwise use `RecognizeMe.entitlements` so `amfid` never rejects unprofiled builds.
    local app_entitlements="$ROOT/RecognizeMe/RecognizeMe.entitlements"
    local settings_app_entitlements="$ROOT/RecognizeMeSettingsApp/RecognizeMeSettingsApp.entitlements"
    if [ -n "${DEVELOPER_ID_PROVISIONING_PROFILE:-}" ]; then
        if [ ! -f "$DEVELOPER_ID_PROVISIONING_PROFILE" ]; then
            echo "ERROR: DEVELOPER_ID_PROVISIONING_PROFILE not found: $DEVELOPER_ID_PROVISIONING_PROFILE" >&2
            exit 1
        fi
        cp "$DEVELOPER_ID_PROVISIONING_PROFILE" "$STAGE_APP/RecognizeMe.app/Contents/embedded.provisionprofile"
        chmod 644 "$STAGE_APP/RecognizeMe.app/Contents/embedded.provisionprofile"
        local profile_plist="$BUILD_ROOT/profile-decoded.plist"
        local merged_entitlements="$BUILD_ROOT/app-merged.entitlements"
        security cms -D -i "$DEVELOPER_ID_PROVISIONING_PROFILE" > "$profile_plist"
        python3 - "$ROOT/RecognizeMe/RecognizeMe.entitlements" "$profile_plist" "$merged_entitlements" <<'PY_ENT'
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
        app_entitlements="$merged_entitlements"
        echo "    Embedded Developer ID provisioning profile (Data Protection Keychain enabled)."
    elif [ -f "$STAGE_APP/RecognizeMe.app/Contents/embedded.provisionprofile" ]; then
        local extracted_entitlements="$BUILD_ROOT/app-merged.entitlements"
        if codesign -d --entitlements :- "$inspect_app_path" > "$extracted_entitlements" 2>/dev/null && [ -s "$extracted_entitlements" ]; then
            app_entitlements="$extracted_entitlements"
        fi
    fi

    ACTIVE_SIGN_LABEL=""
    if [ -n "${DEVELOPER_ID_APP:-}" ]; then
        ACTIVE_SIGN_LABEL="$DEVELOPER_ID_APP"
        echo "    Signing Sparkle.framework and all 3 bundles with Developer ID Application: $DEVELOPER_ID_APP"
        sign_sparkle_framework "$DEVELOPER_ID_APP" "developer-id"
        codesign --force --options runtime --timestamp \
          ${CODESIGN_KEYCHAIN_ARGS[@]+"${CODESIGN_KEYCHAIN_ARGS[@]}"} \
          --entitlements "$app_entitlements" \
          --sign "$DEVELOPER_ID_APP" \
          "$STAGE_APP/RecognizeMe.app"
        codesign --force --options runtime --timestamp \
          ${CODESIGN_KEYCHAIN_ARGS[@]+"${CODESIGN_KEYCHAIN_ARGS[@]}"} \
          --sign "$DEVELOPER_ID_APP" \
          "$STAGE_PREFPANE/RecognizeMe.prefPane"
        codesign --force --options runtime --timestamp \
          ${CODESIGN_KEYCHAIN_ARGS[@]+"${CODESIGN_KEYCHAIN_ARGS[@]}"} \
          --entitlements "$settings_app_entitlements" \
          --sign "$DEVELOPER_ID_APP" \
          "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"
    else
        local local_sign_id
        local_sign_id="$({ codesign -dvv "$inspect_app_path" 2>&1 || true; } | awk -F= '!f && /^Authority=Apple Development:/ {print $2; f=1}')"
        if [ -n "$local_sign_id" ]; then
            ACTIVE_SIGN_LABEL="$local_sign_id"
            echo "    Re-signing Sparkle.framework and detritus-free bundles with Xcode identity: $local_sign_id"
            sign_sparkle_framework "$local_sign_id" "apple-development"
            codesign --force --options runtime \
              --entitlements "$app_entitlements" \
              --sign "$local_sign_id" \
              "$STAGE_APP/RecognizeMe.app"
            codesign --force --options runtime \
              --sign "$local_sign_id" \
              "$STAGE_PREFPANE/RecognizeMe.prefPane"
            codesign --force --options runtime \
              --entitlements "$settings_app_entitlements" \
              --sign "$local_sign_id" \
              "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"
        elif [ "$ALLOW_ADHOC" -eq 1 ]; then
            ACTIVE_SIGN_LABEL="ad-hoc (--allow-adhoc)"
            echo "    WARNING: Falling back to ad-hoc signing (--allow-adhoc). Camera/Accessibility TCC & Keychain ACLs may need re-granting."
            sign_sparkle_framework "-" "adhoc"
            codesign --force --sign - \
              --entitlements "$ROOT/RecognizeMe/RecognizeMe.entitlements" \
              "$STAGE_APP/RecognizeMe.app"
            codesign --force --sign - \
              "$STAGE_PREFPANE/RecognizeMe.prefPane"
            codesign --force --sign - \
              --entitlements "$settings_app_entitlements" \
              "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"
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
    codesign --verify --deep --strict "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    verify_bundle_architectures "$ARCH_VARIANT" \
      "$STAGE_APP/RecognizeMe.app" \
      "$STAGE_PREFPANE/RecognizeMe.prefPane" \
      "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    if [ "$ACTIVE_SIGN_LABEL" != "ad-hoc (--allow-adhoc)" ]; then
        local app_team_id sparkle_team_id pane_team_id settings_app_team_id
        app_team_id="$(codesign -dvv "$STAGE_APP/RecognizeMe.app" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
        sparkle_team_id="$(codesign -dvv "$STAGE_APP/RecognizeMe.app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
        pane_team_id="$(codesign -dvv "$STAGE_PREFPANE/RecognizeMe.prefPane" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
        settings_app_team_id="$(codesign -dvv "$STAGE_SETTINGS_APP/RecognizeMe Settings.app" 2>&1 | awk -F= '/^TeamIdentifier=/ {print $2; exit}')"
        if [ -z "$app_team_id" ] || [ "$app_team_id" = "not set" ] \
           || [ "$app_team_id" != "$sparkle_team_id" ] \
           || [ "$app_team_id" != "$pane_team_id" ] \
           || [ "$app_team_id" != "$settings_app_team_id" ]; then
            echo "ERROR: Team ID mismatch! App=$app_team_id Sparkle=$sparkle_team_id PrefPane=$pane_team_id SettingsApp=$settings_app_team_id" >&2
            exit 1
        fi
        echo "    Team ID parity OK across App, Sparkle, PrefPane, and SettingsApp: $app_team_id"
    fi
}

stage_package() {
    validate_install_scripts

    if [ -z "$APP_SHORT_VER" ] || [ -z "$APP_BUILD_VER" ] || [ -z "$APP_MIN_OS" ]; then
        verify_bundle_metadata "$STAGE_APP/RecognizeMe.app" "$STAGE_PREFPANE/RecognizeMe.prefPane" "$STAGE_SETTINGS_APP/RecognizeMe Settings.app" 0
    fi
    verify_bundle_architectures "$ARCH_VARIANT" \
      "$STAGE_APP/RecognizeMe.app" \
      "$STAGE_PREFPANE/RecognizeMe.prefPane" \
      "$STAGE_SETTINGS_APP/RecognizeMe Settings.app"

    mkdir -p "$STAGE_RESOURCES" "$SCRIPTS_APP" "$SCRIPTS_PREFPANE" "$SCRIPTS_SETTINGS_APP" "$COMP_DIR" "$OUT_DIR"

    echo "==> [4/6] Building non-relocatable component packages via pkgbuild (--compression latest)..."
    cp "$PACKAGING_DIR/scripts/app/preinstall" "$SCRIPTS_APP/preinstall"
    cp "$PACKAGING_DIR/scripts/app/postinstall" "$SCRIPTS_APP/postinstall"
    chmod 755 "$SCRIPTS_APP/preinstall" "$SCRIPTS_APP/postinstall"

    cp "$PACKAGING_DIR/scripts/prefpane/preinstall" "$SCRIPTS_PREFPANE/preinstall"
    cp "$PACKAGING_DIR/scripts/prefpane/postinstall" "$SCRIPTS_PREFPANE/postinstall"
    chmod 755 "$SCRIPTS_PREFPANE/preinstall" "$SCRIPTS_PREFPANE/postinstall"

    cp "$PACKAGING_DIR/scripts/settingsapp/preinstall" "$SCRIPTS_SETTINGS_APP/preinstall"
    cp "$PACKAGING_DIR/scripts/settingsapp/postinstall" "$SCRIPTS_SETTINGS_APP/postinstall"
    chmod 755 "$SCRIPTS_SETTINGS_APP/preinstall" "$SCRIPTS_SETTINGS_APP/postinstall"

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

    cat > "$COMP_DIR/settingsapp-components.plist" <<'EOF_SETTINGS_APP_PLIST'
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
		<string>RecognizeMe Settings.app</string>
	</dict>
</array>
</plist>
EOF_SETTINGS_APP_PLIST

    # Keep PKG receipt versions strictly numeric (`X.Y[.Z].<build>`) while bundle Info.plist
    # retains the full marketing string (e.g. `1.6.0-beta.1`).
    local app_pkg_ver="${APP_SHORT_VER%%-*}.${APP_BUILD_VER}"
    local pane_pkg_ver="${PANE_SHORT_VER%%-*}.${PANE_BUILD_VER}"
    local settings_app_pkg_ver="${SETTINGS_APP_SHORT_VER%%-*}.${SETTINGS_APP_BUILD_VER}"

    pkgbuild \
      --root "$STAGE_APP" \
      --component-plist "$COMP_DIR/app-components.plist" \
      --scripts "$SCRIPTS_APP" \
      --compression latest \
      --min-os-version "$APP_MIN_OS" \
      --identifier "ryo.RecognizeMe.pkg.app" \
      --version "$app_pkg_ver" \
      --install-location "/Applications" \
      "$COMP_DIR/RecognizeMeApp.pkg"

    pkgbuild \
      --root "$STAGE_PREFPANE" \
      --component-plist "$COMP_DIR/prefpane-components.plist" \
      --scripts "$SCRIPTS_PREFPANE" \
      --compression latest \
      --min-os-version "$APP_MIN_OS" \
      --identifier "ryo.RecognizeMe.pkg.prefpane" \
      --version "$pane_pkg_ver" \
      --install-location "/Library/PreferencePanes" \
      "$COMP_DIR/RecognizeMePrefPane.pkg"

    pkgbuild \
      --root "$STAGE_SETTINGS_APP" \
      --component-plist "$COMP_DIR/settingsapp-components.plist" \
      --scripts "$SCRIPTS_SETTINGS_APP" \
      --compression latest \
      --min-os-version "$APP_MIN_OS" \
      --identifier "ryo.RecognizeMe.pkg.settingsapp" \
      --version "$settings_app_pkg_ver" \
      --install-location "/Applications" \
      "$COMP_DIR/RecognizeMeSettingsApp.pkg"

    echo "==> [5/6] Staging bilingual installer resources & assembling unified PKG via productbuild..."
    rm -rf "$STAGE_RESOURCES/en.lproj" "$STAGE_RESOURCES/zh-Hans.lproj"
    cp "$RESOURCES_SRC/background-light.tiff" "$STAGE_RESOURCES/background-light.tiff"
    cp "$RESOURCES_SRC/background-dark.tiff" "$STAGE_RESOURCES/background-dark.tiff"
    ditto --norsrc --noextattr "$RESOURCES_SRC/en.lproj" "$STAGE_RESOURCES/en.lproj"
    ditto --norsrc --noextattr "$RESOURCES_SRC/zh-Hans.lproj" "$STAGE_RESOURCES/zh-Hans.lproj"
    xattr -cr "$STAGE_RESOURCES"

    local dist_xml="$COMP_DIR/distribution.xml"
    sed \
      -e "s/__VERSION__/${app_pkg_ver}/g" \
      -e "s/__MIN_OS_VERSION__/${APP_MIN_OS}/g" \
      -e "s/__HOST_ARCHITECTURES__/${HOST_ARCHITECTURES}/g" \
      "$PACKAGING_DIR/distribution.xml" > "$dist_xml"

    resolve_final_pkg_path
    rm -f "$FINAL_PKG"

    local productbuild_args=(
      --distribution "$dist_xml"
      --resources "$STAGE_RESOURCES"
      --package-path "$COMP_DIR"
    )
    if [ -n "${DEVELOPER_ID_INSTALLER:-}" ]; then
        echo "    Signing installer PKG with Developer ID Installer: $DEVELOPER_ID_INSTALLER"
        productbuild_args+=(--sign "$DEVELOPER_ID_INSTALLER" --timestamp)
        if [ -n "${SIGNING_KEYCHAIN:-}" ]; then
            productbuild_args+=(--keychain "$SIGNING_KEYCHAIN")
        fi
    else
        echo "    Building unsigned local installer PKG (set DEVELOPER_ID_INSTALLER for signed distribution)."
    fi

    productbuild "${productbuild_args[@]}" "$FINAL_PKG"

    if [ -n "${DEVELOPER_ID_INSTALLER:-}" ]; then
        pkgutil --check-signature "$FINAL_PKG"
    fi
}

stage_notarize() {
    resolve_final_pkg_path
    if [ ! -f "$FINAL_PKG" ]; then
        echo "ERROR: PKG file not found for notarization: $FINAL_PKG" >&2
        exit 1
    fi

    echo "==> [6a/6] Apple notarization, stapling, & Gatekeeper assessment..."
    if [ -z "${NOTARY_PROFILE:-}" ]; then
        if [ "$STAGE" = "notarize" ]; then
            echo "ERROR: --stage notarize requires NOTARY_PROFILE to be set." >&2
            exit 1
        fi
        echo "    Notarization skipped (set DEVELOPER_ID_APP, DEVELOPER_ID_INSTALLER & NOTARY_PROFILE to enable)."
        return 0
    fi

    if [ "$STAGE" = "all" ]; then
        if [ -z "${DEVELOPER_ID_APP:-}" ] || [ -z "${DEVELOPER_ID_INSTALLER:-}" ]; then
            echo "ERROR: NOTARY_PROFILE requires both DEVELOPER_ID_APP and DEVELOPER_ID_INSTALLER to be set." >&2
            exit 1
        fi
    else
        # Standalone `--stage notarize` runs without Developer ID .p12 secrets; verify the
        # incoming PKG itself carries a valid Developer ID Installer signature before submitting.
        local pkg_sig_info
        pkg_sig_info="$(pkgutil --check-signature "$FINAL_PKG" 2>&1)" || {
            echo "ERROR: pkgutil --check-signature failed for $FINAL_PKG" >&2
            echo "$pkg_sig_info" >&2
            exit 1
        }
        if ! printf '%s\n' "$pkg_sig_info" | grep -q "Developer ID Installer:"; then
            echo "ERROR: Refusing to notarize PKG without a Developer ID Installer signature:" >&2
            echo "$pkg_sig_info" >&2
            exit 1
        fi
        echo "    Verified incoming PKG Developer ID Installer signature."
    fi

    local notary_auth_args=(--keychain-profile "$NOTARY_PROFILE")
    local resolved_notary_keychain="${NOTARY_KEYCHAIN:-${SIGNING_KEYCHAIN:-}}"
    if [ -n "$resolved_notary_keychain" ]; then
        notary_auth_args+=(--keychain "$resolved_notary_keychain")
    fi

    echo "    Submitting $FINAL_PKG to Apple notary service (profile: $NOTARY_PROFILE)..."
    local notary_plist="$BUILD_ROOT/notary-submit.plist"
    local notary_rc=0
    xcrun notarytool submit "$FINAL_PKG" "${notary_auth_args[@]}" --output-format plist --no-progress --wait >"$notary_plist" || notary_rc=$?

    local notary_id notary_status
    notary_id="$(/usr/libexec/PlistBuddy -c "Print :id" "$notary_plist" 2>/dev/null || true)"
    notary_status="$(/usr/libexec/PlistBuddy -c "Print :status" "$notary_plist" 2>/dev/null || true)"
    echo "    Notary submission id=${notary_id:-unknown} status=${notary_status:-unknown}"

    if [ "$notary_rc" -ne 0 ] || [ "$notary_status" != "Accepted" ]; then
        echo "ERROR: Apple notarization failed (exit=$notary_rc, status=${notary_status:-unknown})." >&2
        cat "$notary_plist" >&2 || true
        if [ -n "$notary_id" ]; then
            echo "    Fetching notarization log for submission $notary_id:" >&2
            xcrun notarytool log "$notary_id" "${notary_auth_args[@]}" >&2 || true
        fi
        exit 1
    fi

    xcrun stapler staple "$FINAL_PKG"
    xcrun stapler validate "$FINAL_PKG"
    spctl --assess --type install -vv "$FINAL_PKG"
}

stage_verify() {
    resolve_final_pkg_path
    if [ ! -f "$FINAL_PKG" ]; then
        echo "ERROR: PKG file not found for verification: $FINAL_PKG" >&2
        exit 1
    fi

    echo "==> [6b/6] Structural, payload, localization & code-signature verification via pkgutil --expand-full..."
    local expand_dir="$BUILD_ROOT/verify_expand"
    rm -rf "$expand_dir"
    pkgutil --expand-full "$FINAL_PKG" "$expand_dir"

    local expanded_app="$expand_dir/RecognizeMeApp.pkg/Payload/RecognizeMe.app"
    local expanded_prefpane="$expand_dir/RecognizeMePrefPane.pkg/Payload/RecognizeMe.prefPane"
    local expanded_settings_app="$expand_dir/RecognizeMeSettingsApp.pkg/Payload/RecognizeMe Settings.app"

    verify_bundle_metadata "$expanded_app" "$expanded_prefpane" "$expanded_settings_app" 0
    verify_bundle_architectures "$ARCH_VARIANT" "$expanded_app" "$expanded_prefpane" "$expanded_settings_app"
    verify_bundle_icons "$expanded_app" "$expanded_prefpane" "$expanded_settings_app"
    python3 "$ROOT/Tools/verify_localization.py" \
      --skip-source-checks \
      --verify-bundle "$expanded_app" \
      --verify-bundle "$expanded_prefpane" \
      --verify-bundle "$expanded_settings_app" \
      --runtime-check

    test -d "$expanded_app"
    test -f "$expanded_app/Contents/Resources/Assets.car"
    test -f "$expanded_app/Contents/Resources/${APP_ICON_NAME}.icns"
    test -d "$expanded_app/Contents/Resources/AntiSpoofLiveness.mlmodelc"
    test -f "$expanded_app/Contents/Resources/manifest.json"
    test -f "$expanded_app/Contents/Resources/Licenses/GPL-3.0.txt"
    test -f "$expanded_app/Contents/Resources/Licenses/AntiSpoofLiveness-LICENSE.txt"
    test -f "$expanded_app/Contents/Resources/Licenses/FacePrintArcFace-NOTICE.md"
    test -f "$expanded_app/Contents/Resources/Licenses/Sparkle-LICENSE.txt"
    test -f "$expanded_app/Contents/Resources/Licenses/NOTICE.md"
    test -f "$expanded_app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
    test -f "$expanded_app/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
    test -d "$expanded_app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"
    test -f "$expanded_app/Contents/Resources/Models/LICENSE.md"
    test ! -e "$expanded_app/Contents/Resources/AntiSpoofLiveness_fp32.mlmodelc"
    test ! -e "$expanded_app/Contents/Resources/AntiSpoofLiveness_fp32.mlpackage"

    test -d "$expanded_prefpane"
    test -f "$expanded_prefpane/Contents/Resources/manifest.json"
    test -f "$expanded_prefpane/Contents/Resources/RecognizeMePrefPane.icns"

    test -d "$expanded_settings_app"
    test -f "$expanded_settings_app/Contents/Resources/Assets.car"
    test -f "$expanded_settings_app/Contents/Resources/${SETTINGS_APP_ICON_NAME}.icns"
    test -f "$expanded_settings_app/Contents/Resources/manifest.json"
    test ! -e "$expanded_settings_app/Contents/Frameworks/Sparkle.framework"

    local settings_app_entitlements_xml
    settings_app_entitlements_xml="$(codesign -d --entitlements :- "$expanded_settings_app" 2>/dev/null || true)"
    if printf '%s' "$settings_app_entitlements_xml" | grep -q "com.apple.security.device.camera"; then
        echo "ERROR: RecognizeMe Settings.app must NOT carry com.apple.security.device.camera entitlement" >&2
        exit 1
    fi
    if ! printf '%s' "$settings_app_entitlements_xml" | grep -q "com.apple.security.hardened-process"; then
        echo "ERROR: RecognizeMe Settings.app missing Enhanced Security hardened-process entitlement" >&2
        exit 1
    fi

    test -x "$expand_dir/RecognizeMeApp.pkg/Scripts/preinstall"
    test -x "$expand_dir/RecognizeMeApp.pkg/Scripts/postinstall"
    test -x "$expand_dir/RecognizeMePrefPane.pkg/Scripts/preinstall"
    test -x "$expand_dir/RecognizeMePrefPane.pkg/Scripts/postinstall"
    test -x "$expand_dir/RecognizeMeSettingsApp.pkg/Scripts/preinstall"
    test -x "$expand_dir/RecognizeMeSettingsApp.pkg/Scripts/postinstall"

    # Confirm bundle signatures survived packaging and notarization intact.
    codesign --verify --deep --strict "$expanded_app"
    codesign --verify --deep --strict "$expanded_prefpane"
    codesign --verify --deep --strict "$expanded_settings_app"

    # Verify installer UI resources, backgrounds, localization, and substituted distribution XML
    test -f "$expand_dir/Resources/background-light.tiff"
    test -f "$expand_dir/Resources/background-dark.tiff"
    local lang_dir page
    for lang_dir in en.lproj zh-Hans.lproj; do
        for page in welcome.html readme.html license.html conclusion.html Localizable.strings; do
            test -f "$expand_dir/Resources/$lang_dir/$page"
        done
    done
    grep -q 'customize="allow"' "$expand_dir/Distribution"
    grep -q "hostArchitectures=\"${HOST_ARCHITECTURES}\"" "$expand_dir/Distribution"
    grep -q "pm_install_check" "$expand_dir/Distribution"
    grep -q "pm_default_select_prefpane" "$expand_dir/Distribution"
    grep -q "pm_default_select_settings_app" "$expand_dir/Distribution"
    grep -q "pm_prefpane_enabled" "$expand_dir/Distribution"
    grep -q "pm_settings_app_enabled" "$expand_dir/Distribution"
    grep -q "choice_app" "$expand_dir/Distribution"
    grep -q "choice_prefpane" "$expand_dir/Distribution"
    grep -q "choice_settings_app" "$expand_dir/Distribution"
    grep -q "os-version min=\"${APP_MIN_OS}\"" "$expand_dir/Distribution"
    if grep -qE "__VERSION__|__MIN_OS_VERSION__|__HOST_ARCHITECTURES__" "$expand_dir/Distribution"; then
        echo "ERROR: Unsubstituted placeholder found in Distribution XML!" >&2
        exit 1
    fi

    echo "    PKG structural & payload verification OK: $FINAL_PKG"
}

print_summary() {
    local pkg_size
    pkg_size=$(du -h "$FINAL_PKG" | awk '{print $1}')

    echo ""
    echo "================================================================"
    echo "PKG_BUILD_AND_VERIFY_OK"
    echo "  Installer : $FINAL_PKG ($pkg_size)"
    echo "  Arch      : ${ARCH_VARIANT} (hostArchitectures=${HOST_ARCHITECTURES})"
    echo "  Channel   : ${CHANNEL} (icon: ${EXPECTED_APP_ICON_NAME})"
    echo "  Version   : ${APP_SHORT_VER} (build ${APP_BUILD_VER}, minOS ${APP_MIN_OS})"
    echo "  Signing   : ${ACTIVE_SIGN_LABEL:-unknown}"
    echo "  UI Pages  : Welcome + ReadMe + Component Licenses + Conclusion (zh-Hans / en)"
    echo "  Payloads  : /Applications/RecognizeMe.app (required)"
    echo "              /Library/PreferencePanes/RecognizeMe.prefPane (default)"
    echo "              /Applications/RecognizeMe Settings.app (optional via Customize)"
    echo "================================================================"
}

case "$STAGE" in
    all)
        stage_build
        stage_sign
        stage_package
        stage_notarize
        stage_verify
        print_summary
        ;;
    build)
        stage_build
        ;;
    sign)
        stage_sign
        ;;
    package)
        stage_package
        ;;
    notarize)
        stage_notarize
        ;;
    verify)
        stage_verify
        ;;
esac

if [ "$ACTION_OPEN" -eq 1 ]; then
    echo "==> Opening installer in Installer.app..."
    open "$FINAL_PKG"
elif [ "$ACTION_INSTALL" -eq 1 ]; then
    echo "==> Installing $FINAL_PKG to / via sudo installer..."
    sudo installer -pkg "$FINAL_PKG" -target /
fi
