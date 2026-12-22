#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the Sparkle 2 verification suite (T1-T6) plus end-to-end
# EdDSA PKG signing, dual-channel (stable + beta) appcast.xml generation, strict
# verify_sparkle_appcast.py positive/negative gate tests, release-notes template checks,
# and 1-byte tamper rejection (T7).
#
# Usage:
#   bash Tools/SparkleUpdateVerification/run_verify_sparkle.sh <path-to-RecognizeMe.app> [--sparkle-bin-dir <dir>] [--ephemeral-key]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP_PATH=""
SPARKLE_BIN_DIR=""
EPHEMERAL_KEY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --ephemeral-key)
            EPHEMERAL_KEY=1
            shift
            ;;
        --sparkle-bin-dir)
            [ $# -ge 2 ] || { echo "ERROR: --sparkle-bin-dir requires a value." >&2; exit 2; }
            SPARKLE_BIN_DIR="$2"
            shift 2
            ;;
        *)
            if [ -z "$APP_PATH" ]; then
                APP_PATH="$1"
            elif [ -z "$SPARKLE_BIN_DIR" ]; then
                SPARKLE_BIN_DIR="$1"
            else
                echo "ERROR: Unexpected argument '$1'." >&2
                exit 2
            fi
            shift
            ;;
    esac
done

if [ -z "$APP_PATH" ] || [ ! -d "$APP_PATH" ]; then
    echo "Usage: $0 <path-to-built-RecognizeMe.app> [--sparkle-bin-dir <dir>] [--ephemeral-key]" >&2
    exit 2
fi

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
    XC_SLICE="$(find "$HOME/Library/Developer/Xcode/DerivedData" "${RUNNER_TEMP:-/tmp}" /tmp -path "*/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Versions/B/Modules" -type d 2>/dev/null | head -n 1 || true)"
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

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN" none \
    -F "$COMPILE_FW_DIR" \
    -framework Sparkle \
    -Xlinker -rpath -Xlinker "$FW_DIR" \
    "$ROOT/RecognizeMeShared/SharedUtilities.swift" \
    "$ROOT/RecognizeMeShared/Localization.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeCommandIPC.swift" \
    "$ROOT/RecognizeMeShared/RecognizeMeSettingsStore.swift" \
    "$ROOT/RecognizeMe/LockScreen/LockScreenSessionMonitor.swift" \
    "$ROOT/RecognizeMe/Platform/HostPlatform.swift" \
    "$ROOT/RecognizeMe/Agent/SparkleUpdateController.swift" \
    "$ROOT/Tools/SparkleUpdateVerification/verify_sparkle_update.swift"

echo "==> Running T1-T6 Swift verification harness..."
"$BIN" "$APP_PATH" "$ROOT"

echo ""
echo "==> Running T7: End-to-end dual-channel (stable + beta) EdDSA appcast, release notes & tamper checks..."
PKG_STABLE_1="$WORK_DIR/RecognizeMe-1.5.0.pkg"
PKG_BETA_1="$WORK_DIR/RecognizeMe-1.6.0-beta.1.pkg"
PKG_BETA_2="$WORK_DIR/RecognizeMe-1.6.0-beta.2.pkg"
PKG_STABLE_2="$WORK_DIR/RecognizeMe-1.6.0.pkg"
printf 'mock-signed-pkg-v1.5.0-payload\n' > "$PKG_STABLE_1"
printf 'mock-signed-pkg-v1.6.0-beta.1-payload\n' > "$PKG_BETA_1"
printf 'mock-signed-pkg-v1.6.0-beta.2-payload\n' > "$PKG_BETA_2"
printf 'mock-signed-pkg-v1.6.0-payload\n' > "$PKG_STABLE_2"

APPCAST_COMMON_ARGS=()
if [ -n "$SPARKLE_BIN_DIR" ] && [ -x "$SPARKLE_BIN_DIR/sign_update" ]; then
    APPCAST_COMMON_ARGS+=(--sparkle-bin-dir "$SPARKLE_BIN_DIR")
    SIGN_UPDATE="$SPARKLE_BIN_DIR/sign_update"
else
    SIGN_UPDATE="$(find "$HOME/Library/Developer/Xcode/DerivedData" "${RUNNER_TEMP:-/tmp}" /tmp -path "*/artifacts/sparkle/Sparkle/bin/sign_update" -type f 2>/dev/null | head -n 1 || true)"
    if [ -n "$SIGN_UPDATE" ]; then
        APPCAST_COMMON_ARGS+=(--sparkle-bin-dir "$(dirname "$SIGN_UPDATE")")
    fi
fi

KEY_ARGS=()
VERIFY_SIGN_ARGS=()
if [ "$EPHEMERAL_KEY" -eq 1 ]; then
    EPHEMERAL_PRIV_FILE="$WORK_DIR/ephemeral-ed25519.key"
    EXPECTED_PUB_KEY="$(swift - "$EPHEMERAL_PRIV_FILE" <<'SWIFT_KEY'
import CryptoKit
import Foundation

let outPath = CommandLine.arguments[1]
let priv = Curve25519.Signing.PrivateKey()
try priv.rawRepresentation.base64EncodedString().write(toFile: outPath, atomically: true, encoding: .utf8)
print(priv.publicKey.rawRepresentation.base64EncodedString())
SWIFT_KEY
    )"
    chmod 600 "$EPHEMERAL_PRIV_FILE"
    KEY_ARGS=(--ed-key-file "$EPHEMERAL_PRIV_FILE")
    VERIFY_SIGN_ARGS=(--ed-key-file "$EPHEMERAL_PRIV_FILE")
else
    EXPECTED_PUB_KEY="$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$ROOT/Packaging/RecognizeMe-Info.plist")"
fi

if [ -z "$SIGN_UPDATE" ] || [ ! -x "$SIGN_UPDATE" ]; then
    echo "ERROR: sign_update binary not found locally for T7 verification." >&2
    exit 1
fi

# Verify release notes template generation for beta (required opt-in & no-downgrade instructions) and stable.
BETA_NOTES="$WORK_DIR/beta-notes.md"
STABLE_NOTES="$WORK_DIR/stable-notes.md"
RAW_NOTES="$WORK_DIR/raw-notes.md"
printf '### Highlights\n\n- Improved lock-screen speed.\n' > "$RAW_NOTES"

python3 "$ROOT/Packaging/generate_release_notes.py" \
    --channel beta \
    --version "1.6.0-beta.1" \
    --body-file "$RAW_NOTES" \
    --output "$BETA_NOTES"
grep -q 'Prerelease (Beta)' "$BETA_NOTES"
grep -q '预发布测试版' "$BETA_NOTES"
grep -q 'receivePrereleaseUpdates' "$BETA_NOTES"
grep -q 'Library/Application Support/RecognizeMe/settings.json' "$BETA_NOTES"
grep -q '不会降级' "$BETA_NOTES"
grep -q 'Improved lock-screen speed.' "$BETA_NOTES"

# Verify beta template is idempotent if re-run over an already-rendered beta body.
BETA_NOTES_RE="$(mktemp "$WORK_DIR/beta-notes-re.XXXXXX.md")"
python3 "$ROOT/Packaging/generate_release_notes.py" \
    --channel beta \
    --version "1.6.0-beta.1" \
    --body-file "$BETA_NOTES" \
    --output "$BETA_NOTES_RE"
MARKER_COUNT="$(grep -c 'recognizeme-prerelease-notice' "$BETA_NOTES_RE")"
[ "$MARKER_COUNT" -eq 1 ] || { echo "FAIL: Beta release notes template duplicated notice marker ($MARKER_COUNT)." >&2; exit 1; }

python3 "$ROOT/Packaging/generate_release_notes.py" \
    --channel stable \
    --version "1.6.0" \
    --body-file "$RAW_NOTES" \
    --output "$STABLE_NOTES"
! grep -q 'recognizeme-prerelease-notice' "$STABLE_NOTES"
! grep -q 'receivePrereleaseUpdates' "$STABLE_NOTES"

# Step 7a: Initial stable release 1.5.0 (build 202612090754) -> NO <sparkle:channel>.
APPCAST_1="$WORK_DIR/appcast-1-stable.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_STABLE_1" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.5.0/RecognizeMe-1.5.0.pkg" \
    --version "202612090754" \
    --short-version "1.5.0" \
    --channel stable \
    --min-os "15.0" \
    --release-notes-url "https://github.com/RyouDYFZ/RecognizeMe/releases/tag/v1.5.0" \
    --release-notes-markdown "$ROOT/Packaging/release-notes-first-signed-migration.md" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_1"

! grep -q '<sparkle:channel>' "$APPCAST_1"
python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_1" \
    --expected-version "202612090754" \
    --expected-short-version "1.5.0" \
    --expected-channel stable \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

# Step 7b: Beta release 1.6.0-beta.1 (build 202612101500) -> adds <sparkle:channel>beta</sparkle:channel> alongside 1.5.0.
APPCAST_2="$WORK_DIR/appcast-2-beta1.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_BETA_1" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.6.0-beta.1/RecognizeMe-1.6.0-beta.1.pkg" \
    --version "202612101500" \
    --short-version "1.6.0-beta.1" \
    --channel beta \
    --min-os "15.0" \
    --release-notes-url "https://github.com/RyouDYFZ/RecognizeMe/releases/tag/v1.6.0-beta.1" \
    --release-notes-markdown "$BETA_NOTES" \
    --previous-appcast "$APPCAST_1" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_2"

grep -q '<sparkle:channel>beta</sparkle:channel>' "$APPCAST_2"
grep -q '<sparkle:version>202612101500</sparkle:version>' "$APPCAST_2"
grep -q '<sparkle:version>202612090754</sparkle:version>' "$APPCAST_2"
grep -q '<blockquote>' "$APPCAST_2"
! grep -q '<p>&gt;</p>' "$APPCAST_2"
python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_2" \
    --expected-version "202612101500" \
    --expected-short-version "1.6.0-beta.1" \
    --expected-channel beta \
    --previous-appcast "$APPCAST_1" \
    --require-both-channels \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

# Step 7c: Beta release 1.6.0-beta.2 (build 202612101600) -> replaces beta.1 (only latest beta kept) while preserving 1.5.0 stable.
APPCAST_3="$WORK_DIR/appcast-3-beta2.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_BETA_2" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.6.0-beta.2/RecognizeMe-1.6.0-beta.2.pkg" \
    --version "202612101600" \
    --short-version "1.6.0-beta.2" \
    --channel beta \
    --min-os "15.0" \
    --previous-appcast "$APPCAST_2" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_3"

! grep -q '1.6.0-beta.1' "$APPCAST_3"
grep -q '1.6.0-beta.2' "$APPCAST_3"
grep -q '1.5.0' "$APPCAST_3"
python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_3" \
    --expected-version "202612101600" \
    --expected-short-version "1.6.0-beta.2" \
    --expected-channel beta \
    --previous-appcast "$APPCAST_2" \
    --require-both-channels \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

# Step 7d: Stable release 1.6.0 (build 202612110000 > beta.2) -> preserves latest beta alongside 1.6.0 + 1.5.0 stable!
APPCAST_4="$WORK_DIR/appcast-4-stable2.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_STABLE_2" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.6.0/RecognizeMe-1.6.0.pkg" \
    --version "202612110000" \
    --short-version "1.6.0" \
    --channel stable \
    --min-os "15.0" \
    --release-notes-markdown "$STABLE_NOTES" \
    --previous-appcast "$APPCAST_3" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_4"

python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_4" \
    --expected-version "202612110000" \
    --expected-short-version "1.6.0" \
    --expected-channel stable \
    --previous-appcast "$APPCAST_3" \
    --require-both-channels \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

# Step 7e: Retry after a failed publish -> a historical item with the SAME sparkle:version
# must be superseded by this generation (new enclosure), never kept with its stale enclosure.
STALE_VERSION="202612110100"
PKG_STABLE_3="$WORK_DIR/RecognizeMe-1.6.0-retry.pkg"
printf 'mock-signed-pkg-v1.6.0-retry\n' > "$PKG_STABLE_3"
STALE_FEED="$WORK_DIR/appcast-4-stale-same-version.xml"
python3 - "$APPCAST_4" "$STALE_FEED" "$STALE_VERSION" <<'PY'
import sys
import xml.etree.ElementTree as ET

src, dst, version = sys.argv[1:]
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", ns)
ET.register_namespace("dc", "http://purl.org/dc/elements/1.1/")
root = ET.parse(src).getroot()
channel = root.find("channel")
stale = ET.Element("item")
ET.SubElement(stale, "title").text = "RecognizeMe 1.6.0"
ET.SubElement(stale, f"{{{ns}}}version").text = version
ET.SubElement(stale, f"{{{ns}}}shortVersionString").text = "1.6.0-beta.3"
ET.SubElement(stale, f"{{{ns}}}minimumSystemVersion").text = "15.0"
ET.SubElement(stale, f"{{{ns}}}channel").text = "beta"
enclosure = ET.SubElement(stale, "enclosure")
enclosure.set("url", "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.6.0-beta.3/RecognizeMe-1.6.0-beta.3-stale.pkg")
enclosure.set("length", "111")
enclosure.set("type", "application/octet-stream")
enclosure.set(f"{{{ns}}}installationType", "package")
enclosure.set(f"{{{ns}}}edSignature", "STALE" * 16 + "AAAAAA==")
channel.insert(0, stale)
ET.ElementTree(root).write(dst, encoding="utf-8", xml_declaration=True)
PY

RETRY_APPCAST="$WORK_DIR/appcast-5-retry-same-version.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_STABLE_3" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.6.0/RecognizeMe-1.6.0-retry.pkg" \
    --version "$STALE_VERSION" \
    --short-version "1.6.0" \
    --channel stable \
    --min-os "15.0" \
    --previous-appcast "$STALE_FEED" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$RETRY_APPCAST"

RETRY_LEN="$(stat -f '%z' "$PKG_STABLE_3")"
RETRY_SIG="$("$SIGN_UPDATE" ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} -p "$PKG_STABLE_3" | tr -d '[:space:]')"
python3 - "$RETRY_APPCAST" "$STALE_VERSION" "$RETRY_LEN" "$RETRY_SIG" <<'PY'
import sys
import xml.etree.ElementTree as ET

appcast, version, expected_len, expected_sig = sys.argv[1:]
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
root = ET.parse(appcast).getroot()
items = root.findall("./channel/item")
same = [item for item in items if (item.findtext(f"{{{ns}}}version") or "").strip() == version]
assert len(same) == 1, f"expected exactly one item for build {version}, found {len(same)}"
enclosure = same[0].find("enclosure")
assert enclosure is not None, "target item has no enclosure"
assert enclosure.get("length") == expected_len, f"stale enclosure length survived: {enclosure.get('length')!r}"
assert enclosure.get(f"{{{ns}}}edSignature") == expected_sig, "stale enclosure signature survived"
assert (same[0].findtext(f"{{{ns}}}shortVersionString") or "").strip() == "1.6.0"
assert "1.6.0-beta.3" not in ET.tostring(root, encoding="unicode"), "historical item with the same build survived"
assert "111" not in [e.get("length") for e in root.findall(".//enclosure")], "stale 111-byte enclosure survived"
print(f"retry override OK: build {version} carries the new {expected_len}-byte enclosure")
PY

python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$RETRY_APPCAST" \
    --expected-version "$STALE_VERSION" \
    --expected-short-version "1.6.0" \
    --expected-channel stable \
    --require-both-channels \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

# Step 7f: Negative gate tests -> verifier MUST reject missing channel tag, lower stable build, and 1-byte tamper!
BAD_NO_BETA_CHANNEL="$WORK_DIR/bad-no-beta-channel.xml"
sed 's|<sparkle:channel>beta</sparkle:channel>||' "$APPCAST_3" > "$BAD_NO_BETA_CHANNEL"
if python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$BAD_NO_BETA_CHANNEL" \
    --expected-version "202612101600" \
    --expected-short-version "1.6.0-beta.2" \
    --expected-channel beta \
    --require-both-channels >/dev/null 2>&1; then
    echo "FAIL: verify_sparkle_appcast.py unexpectedly accepted a beta item missing <sparkle:channel>beta</sparkle:channel>!" >&2
    exit 1
fi

BAD_STABLE_LOWER_BUILD="$WORK_DIR/bad-lower-build.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_STABLE_2" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.6.0/RecognizeMe-1.6.0.pkg" \
    --version "202612101550" \
    --short-version "1.6.0" \
    --channel stable \
    --min-os "15.0" \
    --previous-appcast "$APPCAST_3" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$BAD_STABLE_LOWER_BUILD"
if python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$BAD_STABLE_LOWER_BUILD" \
    --expected-version "202612101550" \
    --expected-short-version "1.6.0" \
    --expected-channel stable \
    --require-both-channels >/dev/null 2>&1; then
    echo "FAIL: verify_sparkle_appcast.py unexpectedly accepted stable build <= beta build!" >&2
    exit 1
fi

BAD_DOCTYPE_XML="$WORK_DIR/bad-doctype.xml"
python3 -c 'import sys; t=open(sys.argv[1]).read(); open(sys.argv[2],"w").write(t.replace("<rss ", "<!DOCTYPE rss [<!ENTITY x \"y\">]>\n<rss ", 1))' "$APPCAST_4" "$BAD_DOCTYPE_XML"
if python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$BAD_DOCTYPE_XML" \
    --expected-version "202612110000" \
    --expected-short-version "1.6.0" \
    --expected-channel stable >/dev/null 2>&1; then
    echo "FAIL: verify_sparkle_appcast.py unexpectedly accepted XML with DOCTYPE/ENTITY!" >&2
    exit 1
fi

python3 -B "$ROOT/Tools/SparkleUpdateVerification/verify_feed_properties.py" \
    "$APPCAST_1" "$WORK_DIR" "$SIGN_UPDATE" "${EPHEMERAL_PRIV_FILE:-}" "$EXPECTED_PUB_KEY"

# Step 7g: Per-architecture Sparkle feeds (arm64 with hardwareRequirements=arm64; x86_64 without).
APPCAST_ARM64="$WORK_DIR/appcast-arm64.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_STABLE_2" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.7.0/RecognizeMe-1.7.0-arm64.pkg" \
    --version "202612120000" \
    --short-version "1.7.0" \
    --channel stable \
    --min-os "15.0" \
    --hardware-requirements "arm64" \
    --previous-appcast "$APPCAST_4" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_ARM64"

python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_ARM64" \
    --expected-version "202612120000" \
    --expected-short-version "1.7.0" \
    --expected-channel stable \
    --expected-download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.7.0/RecognizeMe-1.7.0-arm64.pkg" \
    --expected-hardware-requirements "arm64" \
    --previous-appcast "$APPCAST_4" \
    --require-both-channels \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

APPCAST_X86="$WORK_DIR/appcast-x86_64.xml"
bash "$ROOT/Packaging/generate_sparkle_appcast.sh" \
    ${APPCAST_COMMON_ARGS[@]+"${APPCAST_COMMON_ARGS[@]}"} \
    ${KEY_ARGS[@]+"${KEY_ARGS[@]}"} \
    --pkg "$PKG_STABLE_2" \
    --download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.7.0/RecognizeMe-1.7.0-x86_64.pkg" \
    --version "202612120000" \
    --short-version "1.7.0" \
    --channel stable \
    --min-os "15.0" \
    --expected-public-key "$EXPECTED_PUB_KEY" \
    --output "$APPCAST_X86"

python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_X86" \
    --expected-version "202612120000" \
    --expected-short-version "1.7.0" \
    --expected-channel stable \
    --expected-download-url "https://github.com/RyouDYFZ/RecognizeMe/releases/download/v1.7.0/RecognizeMe-1.7.0-x86_64.pkg" \
    --expected-hardware-requirements "none" \
    --sign-update "$SIGN_UPDATE" \
    ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"}

if python3 "$ROOT/Packaging/verify_sparkle_appcast.py" \
    --appcast "$APPCAST_X86" \
    --expected-version "202612120000" \
    --expected-short-version "1.7.0" \
    --expected-channel stable \
    --expected-hardware-requirements "arm64" >/dev/null 2>&1; then
    echo "FAIL: verify_sparkle_appcast.py unexpectedly accepted x86_64 feed when expecting hardwareRequirements=arm64!" >&2
    exit 1
fi

# Tamper tests: 1-byte mutation to PKG or appcast.xml MUST fail EdDSA verification!
SIG_STABLE_2="$(python3 -c 'import re, sys; m=re.search(r"sparkle:edSignature=\"([^\"]+)\"", open(sys.argv[1]).read()); print(m.group(1))' "$APPCAST_4")"
"$SIGN_UPDATE" ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"} --verify "$PKG_STABLE_2" "$SIG_STABLE_2"

cp "$PKG_STABLE_2" "$WORK_DIR/tampered.pkg"
printf 'X' >> "$WORK_DIR/tampered.pkg"
if "$SIGN_UPDATE" ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"} --verify "$WORK_DIR/tampered.pkg" "$SIG_STABLE_2" >/dev/null 2>&1; then
    echo "FAIL: Tampered PKG unexpectedly passed EdDSA verification!" >&2
    exit 1
fi

sed 's/1\.6\.0/1.6.9/' "$APPCAST_4" > "$WORK_DIR/tampered-appcast.xml"
if "$SIGN_UPDATE" ${VERIFY_SIGN_ARGS[@]+"${VERIFY_SIGN_ARGS[@]}"} --verify "$WORK_DIR/tampered-appcast.xml" >/dev/null 2>&1; then
    echo "FAIL: Tampered appcast.xml unexpectedly passed EdDSA verification!" >&2
    exit 1
fi

echo "[PASS] T7: Dual-channel & per-arch (arm64/x86_64) EdDSA PKG/appcast generation, release-notes templates, channel/monotonicity gates, and 1-byte tamper rejection verified."
