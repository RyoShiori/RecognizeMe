#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# RecognizeMe Sparkle 2 Appcast Generator & EdDSA Signer (PKG Guided Package Updates)
#
# Signs a built macOS installer `.pkg` with Sparkle 2.10.1's `sign_update`, builds or updates
# `appcast.xml` with `sparkle:installationType="package"` (preserving recent release items when
# `--previous-appcast` is provided), signs `appcast.xml` itself so `SURequireSignedFeed = YES`
# passes strictly, and verifies both EdDSA signatures before exiting.
#
# Usage:
#   bash Packaging/generate_sparkle_appcast.sh \
#     --pkg <path-to-pkg> \
#     --download-url <https://.../RecognizeMe-x.y.z.pkg> \
#     --version <CFBundleVersion> \
#     --short-version <CFBundleShortVersionString> \
#     --output <path-to-appcast.xml> \
#     [--channel stable|beta] \
#     [--min-os 15.0] \
#     [--hardware-requirements arm64] \
#     [--release-notes-url <https://github.com/.../releases/tag/vX.Y.Z>] \
#     [--release-notes-markdown <path-to-md-file>] \
#     [--previous-appcast <path-to-previous-appcast.xml>] \
#     [--max-items 10] \
#     [--ed-key-file <path-to-private-key-file>] \
#     [--expected-public-key <base64-SUPublicEDKey>] \
#     [--sparkle-bin-dir <dir-containing-sign_update>] \
#     [--allow-http]
#
set -euo pipefail

SPARKLE_VERSION="2.10.1"
SPARKLE_ARCHIVE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_ARCHIVE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"

PKG_PATH=""
DOWNLOAD_URL=""
BUILD_VERSION=""
SHORT_VERSION=""
CHANNEL="stable"
MIN_OS="15.0"
HARDWARE_REQUIREMENTS=""
RELEASE_NOTES_URL=""
RELEASE_NOTES_MD=""
PREVIOUS_APPCAST=""
MAX_ITEMS="10"
OUTPUT_PATH=""
METADATA_JSON_PATH=""
ED_KEY_FILE=""
EXPECTED_PUBLIC_KEY=""
SPARKLE_BIN_DIR=""
ALLOW_HTTP=0

usage() {
    sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --pkg)
            [ $# -ge 2 ] || { echo "ERROR: --pkg requires a value." >&2; exit 2; }
            PKG_PATH="$2"
            shift 2
            ;;
        --download-url)
            [ $# -ge 2 ] || { echo "ERROR: --download-url requires a value." >&2; exit 2; }
            DOWNLOAD_URL="$2"
            shift 2
            ;;
        --version)
            [ $# -ge 2 ] || { echo "ERROR: --version requires a value." >&2; exit 2; }
            BUILD_VERSION="$2"
            shift 2
            ;;
        --short-version)
            [ $# -ge 2 ] || { echo "ERROR: --short-version requires a value." >&2; exit 2; }
            SHORT_VERSION="$2"
            shift 2
            ;;
        --channel)
            [ $# -ge 2 ] || { echo "ERROR: --channel requires a value." >&2; exit 2; }
            CHANNEL="$2"
            shift 2
            ;;
        --min-os)
            [ $# -ge 2 ] || { echo "ERROR: --min-os requires a value." >&2; exit 2; }
            MIN_OS="$2"
            shift 2
            ;;
        --hardware-requirements)
            [ $# -ge 2 ] || { echo "ERROR: --hardware-requirements requires a value." >&2; exit 2; }
            HARDWARE_REQUIREMENTS="$2"
            shift 2
            ;;
        --release-notes-url)
            [ $# -ge 2 ] || { echo "ERROR: --release-notes-url requires a value." >&2; exit 2; }
            RELEASE_NOTES_URL="$2"
            shift 2
            ;;
        --release-notes-markdown)
            [ $# -ge 2 ] || { echo "ERROR: --release-notes-markdown requires a value." >&2; exit 2; }
            RELEASE_NOTES_MD="$2"
            shift 2
            ;;
        --previous-appcast)
            [ $# -ge 2 ] || { echo "ERROR: --previous-appcast requires a value." >&2; exit 2; }
            PREVIOUS_APPCAST="$2"
            shift 2
            ;;
        --max-items)
            [ $# -ge 2 ] || { echo "ERROR: --max-items requires a value." >&2; exit 2; }
            MAX_ITEMS="$2"
            shift 2
            ;;
        --output)
            [ $# -ge 2 ] || { echo "ERROR: --output requires a value." >&2; exit 2; }
            OUTPUT_PATH="$2"
            shift 2
            ;;
        --metadata-json)
            [ $# -ge 2 ] || { echo "ERROR: --metadata-json requires a value." >&2; exit 2; }
            METADATA_JSON_PATH="$2"
            shift 2
            ;;
        --ed-key-file)
            [ $# -ge 2 ] || { echo "ERROR: --ed-key-file requires a value." >&2; exit 2; }
            ED_KEY_FILE="$2"
            shift 2
            ;;
        --expected-public-key)
            [ $# -ge 2 ] || { echo "ERROR: --expected-public-key requires a value." >&2; exit 2; }
            EXPECTED_PUBLIC_KEY="$2"
            shift 2
            ;;
        --sparkle-bin-dir)
            [ $# -ge 2 ] || { echo "ERROR: --sparkle-bin-dir requires a value." >&2; exit 2; }
            SPARKLE_BIN_DIR="$2"
            shift 2
            ;;
        --allow-http)
            ALLOW_HTTP=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option '$1'." >&2
            exit 2
            ;;
    esac
done

[ -n "$PKG_PATH" ] && [ -f "$PKG_PATH" ] || { echo "ERROR: Valid --pkg path is required." >&2; exit 2; }
[ -n "$DOWNLOAD_URL" ] || { echo "ERROR: --download-url is required." >&2; exit 2; }
[ -n "$BUILD_VERSION" ] || { echo "ERROR: --version is required." >&2; exit 2; }
[ -n "$SHORT_VERSION" ] || { echo "ERROR: --short-version is required." >&2; exit 2; }
[ -n "$OUTPUT_PATH" ] || { echo "ERROR: --output is required." >&2; exit 2; }

case "$CHANNEL" in
    stable)
        if [[ ! "$SHORT_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
            echo "ERROR: Stable channel requires numeric X.Y[.Z] --short-version (got: $SHORT_VERSION)." >&2
            exit 2
        fi
        ;;
    beta)
        if [[ ! "$SHORT_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?-beta\.[0-9]+$ ]]; then
            echo "ERROR: Beta channel requires X.Y[.Z]-beta.N --short-version (got: $SHORT_VERSION)." >&2
            exit 2
        fi
        ;;
    *)
        echo "ERROR: Unknown --channel '$CHANNEL'. Expected one of: stable, beta." >&2
        exit 2
        ;;
esac

if [ -n "$HARDWARE_REQUIREMENTS" ]; then
    if [[ ! "$HARDWARE_REQUIREMENTS" =~ ^[a-z0-9_,]+$ ]]; then
        echo "ERROR: Invalid --hardware-requirements '$HARDWARE_REQUIREMENTS' (allowed pattern: ^[a-z0-9_,]+$)." >&2
        exit 2
    fi
fi

if [ "$ALLOW_HTTP" -eq 0 ]; then
    if [[ "$DOWNLOAD_URL" != https://* ]]; then
        echo "ERROR: --download-url must use https:// (pass --allow-http for local test servers only): $DOWNLOAD_URL" >&2
        exit 2
    fi
    if [ -n "$RELEASE_NOTES_URL" ] && [[ "$RELEASE_NOTES_URL" != https://* ]]; then
        echo "ERROR: --release-notes-url must use https://: $RELEASE_NOTES_URL" >&2
        exit 2
    fi
fi

if [ -n "$ED_KEY_FILE" ] && [ ! -f "$ED_KEY_FILE" ]; then
    echo "ERROR: --ed-key-file does not exist: $ED_KEY_FILE" >&2
    exit 2
fi

TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-sparkle-appcast.XXXXXXXXXX")"
chmod 700 "$TEMP_DIR"
cleanup() {
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

resolve_sparkle_bin_dir() {
    if [ -n "$SPARKLE_BIN_DIR" ] && [ -x "$SPARKLE_BIN_DIR/sign_update" ]; then
        printf '%s\n' "$SPARKLE_BIN_DIR"
        return 0
    fi

    # Search Xcode SPM artifact caches first so offline/local builds don't re-download.
    local candidate
    for candidate in \
        "$HOME"/Library/Developer/Xcode/DerivedData/RecognizeMe-*/SourcePackages/artifacts/sparkle/Sparkle/bin \
        "${RUNNER_TEMP:-/nonexistent}"/pkg-build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin; do
        if [ -x "$candidate/sign_update" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    local tarball="$TEMP_DIR/Sparkle-${SPARKLE_VERSION}.tar.xz"
    echo "==> Downloading pinned Sparkle ${SPARKLE_VERSION} CLI tools..." >&2
    curl -fsSL -A "RecognizeMe-Release-CI/1.0" "$SPARKLE_ARCHIVE_URL" -o "$tarball"
    local actual_sha256
    actual_sha256="$(shasum -a 256 "$tarball" | awk '{print tolower($1)}')"
    if [ "$actual_sha256" != "$SPARKLE_ARCHIVE_SHA256" ]; then
        echo "ERROR: Sparkle-${SPARKLE_VERSION}.tar.xz SHA-256 mismatch! Expected $SPARKLE_ARCHIVE_SHA256, got $actual_sha256" >&2
        exit 1
    fi
    mkdir -p "$TEMP_DIR/sparkle-tools"
    tar -xf "$tarball" -C "$TEMP_DIR/sparkle-tools" bin
    [ -x "$TEMP_DIR/sparkle-tools/bin/sign_update" ] || {
        echo "ERROR: sign_update not found inside Sparkle-${SPARKLE_VERSION}.tar.xz" >&2
        exit 1
    }
    printf '%s\n' "$TEMP_DIR/sparkle-tools/bin"
}

RESOLVED_BIN_DIR="$(resolve_sparkle_bin_dir)"
SIGN_UPDATE="$RESOLVED_BIN_DIR/sign_update"
GENERATE_KEYS="$RESOLVED_BIN_DIR/generate_keys"

# Optional key-parity guard: verify signing private key matches expected `SUPublicEDKey`.
if [ -n "$EXPECTED_PUBLIC_KEY" ]; then
    DERIVED_PUB_KEY=""
    if [ -n "$ED_KEY_FILE" ]; then
        DERIVED_PUB_KEY="$(swift - "$ED_KEY_FILE" <<'SWIFT_CHECK'
import CryptoKit
import Foundation

let keyPath = CommandLine.arguments[1]
let raw = try String(contentsOfFile: keyPath, encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let decoded = Data(base64Encoded: raw) else {
    fputs("ERROR: EdDSA private key file is not valid Base64.\n", stderr)
    exit(1)
}
switch decoded.count {
case 32:
    let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: decoded)
    print(priv.publicKey.rawRepresentation.base64EncodedString())
case 64:
    let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: decoded.prefix(32))
    print(priv.publicKey.rawRepresentation.base64EncodedString())
case 96:
    print(decoded.suffix(32).base64EncodedString())
default:
    fputs("ERROR: Unexpected EdDSA key length (\(decoded.count) bytes).\n", stderr)
    exit(1)
}
SWIFT_CHECK
        )"
    elif [ -x "$GENERATE_KEYS" ]; then
        DERIVED_PUB_KEY="$("$GENERATE_KEYS" -p | tr -d '[:space:]')"
    fi

    if [ -z "$DERIVED_PUB_KEY" ]; then
        echo "ERROR: Could not derive Sparkle EdDSA public key to verify against --expected-public-key (fail-closed)." >&2
        exit 1
    fi
    if [ "$DERIVED_PUB_KEY" != "$EXPECTED_PUBLIC_KEY" ]; then
        echo "ERROR: Sparkle EdDSA signing key mismatch! Private key public value '$DERIVED_PUB_KEY' != SUPublicEDKey '$EXPECTED_PUBLIC_KEY'." >&2
        exit 1
    fi
    echo "==> Verified Sparkle EdDSA signing key matches SUPublicEDKey."
fi

SIGN_KEY_ARGS=()
if [ -n "$ED_KEY_FILE" ]; then
    SIGN_KEY_ARGS=(--ed-key-file "$ED_KEY_FILE")
fi

echo "==> Signing PKG with Sparkle EdDSA: $(basename "$PKG_PATH")"
PKG_ED_SIGNATURE="$("$SIGN_UPDATE" ${SIGN_KEY_ARGS[@]+"${SIGN_KEY_ARGS[@]}"} -p "$PKG_PATH" | tr -d '[:space:]')"
PYTHONPATH="$(cd "$(dirname "$0")" && pwd)" python3 -B "$(cd "$(dirname "$0")" && pwd)/sparkle_history.py" validate-signature "$PKG_ED_SIGNATURE" >/dev/null

"$SIGN_UPDATE" ${SIGN_KEY_ARGS[@]+"${SIGN_KEY_ARGS[@]}"} --verify "$PKG_PATH" "$PKG_ED_SIGNATURE"
PKG_LENGTH="$(stat -f '%z' "$PKG_PATH")"

mkdir -p "$(dirname "$OUTPUT_PATH")"
STAGED_XML="$TEMP_DIR/appcast.xml"

PYTHONPATH="$(cd "$(dirname "$0")" && pwd)" python3 -B - \
    "$STAGED_XML" \
    "$DOWNLOAD_URL" \
    "$BUILD_VERSION" \
    "$SHORT_VERSION" \
    "$CHANNEL" \
    "$MIN_OS" \
    "$PKG_LENGTH" \
    "$PKG_ED_SIGNATURE" \
    "$RELEASE_NOTES_URL" \
    "$RELEASE_NOTES_MD" \
    "$PREVIOUS_APPCAST" \
    "$MAX_ITEMS" \
    "$HARDWARE_REQUIREMENTS" <<'PY'
import email.utils
import html
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from sparkle_history import SPARKLE_NS, item_value, previous_items, validate_ed25519_signature

(
    output_xml,
    download_url,
    build_version,
    short_version,
    release_channel,
    min_os,
    pkg_length,
    pkg_sig,
    release_notes_url,
    release_notes_md_path,
    previous_appcast_path,
    max_items_raw,
    hardware_requirements,
) = sys.argv[1:]

max_items = max(1, int(max_items_raw))
DC_NS = "http://purl.org/dc/elements/1.1/"


def markdown_to_safe_html(md_text: str) -> str:
    """Minimal, deterministic Markdown-to-HTML converter for Sparkle release notes (zero JS)."""
    lines = md_text.strip().splitlines()
    blocks: list[str] = []
    in_list = False
    in_blockquote = False

    def inline_fmt(s: str) -> str:
        escaped = html.escape(s, quote=True)
        escaped = re.sub(r"`([^`]+)`", r"<code>\1</code>", escaped)
        escaped = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", escaped)
        return escaped

    def close_containers() -> None:
        nonlocal in_list, in_blockquote
        if in_list:
            blocks.append("</ul>")
            in_list = False
        if in_blockquote:
            blocks.append("</blockquote>")
            in_blockquote = False

    for raw in lines:
        line = raw.strip()
        if not line:
            close_containers()
            continue
        if line.startswith("<!--") and line.endswith("-->"):
            continue
        if line == ">" or line.startswith("> "):
            if in_list:
                blocks.append("</ul>")
                in_list = False
            if not in_blockquote:
                blocks.append("<blockquote>")
                in_blockquote = True
            quote_text = line[2:].strip() if line.startswith("> ") else ""
            if quote_text:
                blocks.append(f"<p>{inline_fmt(quote_text)}</p>")
            continue
        if in_blockquote:
            blocks.append("</blockquote>")
            in_blockquote = False
        if line in ("---", "***", "___"):
            if in_list:
                blocks.append("</ul>")
                in_list = False
            blocks.append("<hr/>")
        elif line.startswith("### "):
            if in_list:
                blocks.append("</ul>")
                in_list = False
            blocks.append(f"<h4>{inline_fmt(line[4:])}</h4>")
        elif line.startswith("## "):
            if in_list:
                blocks.append("</ul>")
                in_list = False
            blocks.append(f"<h3>{inline_fmt(line[3:])}</h3>")
        elif line.startswith("# "):
            if in_list:
                blocks.append("</ul>")
                in_list = False
            blocks.append(f"<h2>{inline_fmt(line[2:])}</h2>")
        elif line.startswith(("- ", "* ")):
            if not in_list:
                blocks.append("<ul>")
                in_list = True
            blocks.append(f"<li>{inline_fmt(line[2:])}</li>")
        else:
            if in_list:
                blocks.append("</ul>")
                in_list = False
            blocks.append(f"<p>{inline_fmt(line)}</p>")

    close_containers()
    return "\n".join(blocks)


def escape_cdata(content: str) -> str:
    return content.replace("]]>", "]]]]><![CDATA[>")


def xml_escape(val: str) -> str:
    return html.escape(val, quote=True)


pub_date = email.utils.formatdate(usegmt=True)
desc_html = ""
if release_notes_md_path and Path(release_notes_md_path).is_file():
    raw_md = Path(release_notes_md_path).read_text(encoding="utf-8").strip()
    if raw_md:
        desc_html = markdown_to_safe_html(raw_md)

new_item_lines = [
    "    <item>",
    f"      <title>RecognizeMe {xml_escape(short_version)}</title>",
    f"      <pubDate>{xml_escape(pub_date)}</pubDate>",
    f"      <sparkle:version>{xml_escape(build_version)}</sparkle:version>",
    f"      <sparkle:shortVersionString>{xml_escape(short_version)}</sparkle:shortVersionString>",
    f"      <sparkle:minimumSystemVersion>{xml_escape(min_os)}</sparkle:minimumSystemVersion>",
]
if hardware_requirements:
    new_item_lines.append(
        f"      <sparkle:hardwareRequirements>{xml_escape(hardware_requirements)}</sparkle:hardwareRequirements>"
    )
if release_channel == "beta":
    new_item_lines.append("      <sparkle:channel>beta</sparkle:channel>")
if release_notes_url:
    new_item_lines.append(
        f"      <sparkle:fullReleaseNotesLink>{xml_escape(release_notes_url)}</sparkle:fullReleaseNotesLink>"
    )
if desc_html:
    new_item_lines.append(f"      <description><![CDATA[{escape_cdata(desc_html)}]]></description>")
new_item_lines.append(
    f'      <enclosure url="{xml_escape(download_url)}" '
    f'length="{xml_escape(pkg_length)}" '
    f'type="application/octet-stream" '
    f'sparkle:installationType="package" '
    f'sparkle:edSignature="{xml_escape(pkg_sig)}"/>'
)
new_item_lines.append("    </item>")
new_item_rendered = "\n".join(new_item_lines)

prev_stable_items: list[str] = []
prev_beta_items: list[str] = []

if previous_appcast_path:
    ET.register_namespace("sparkle", SPARKLE_NS)
    ET.register_namespace("dc", DC_NS)
    # Retried releases must be idempotent: any historical item that shares THIS build's
    # sparkle:version (or the same channel + shortVersionString) is superseded by the item
    # generated below, so its old enclosure never survives.
    seen_versions = {build_version}
    seen_channel_short = {(release_channel, short_version)}
    for item in previous_items(previous_appcast_path):
        prev_ver = item_value(item, "version")
        prev_short = item_value(item, "shortVersionString")
        chan_el = item.find(f"{{{SPARKLE_NS}}}channel")
        prev_chan = chan_el.text.strip() if chan_el is not None and chan_el.text else ""
        prev_chan_key = prev_chan or "stable"

        # Same sparkle:version => this generation wins; never carry the previous
        # attempt's enclosure/signature forward.
        if not prev_ver or prev_ver == build_version or prev_ver in seen_versions:
            continue
        if prev_short and (prev_chan_key, prev_short) in seen_channel_short:
            continue
        seen_versions.add(prev_ver)
        if prev_short:
            seen_channel_short.add((prev_chan_key, prev_short))

        item_xml = ET.tostring(item, encoding="unicode").strip()
        # Remove redundant namespace re-declarations produced by ElementTree.
        item_xml = re.sub(r'\s+xmlns:sparkle="[^"]+"', "", item_xml)
        item_xml = re.sub(r'\s+xmlns:dc="[^"]+"', "", item_xml)
        indented = "\n".join("    " + ln if ln.strip() else ln for ln in item_xml.splitlines())

        if prev_chan == "beta":
            prev_beta_items.append(indented)
        elif not prev_chan:
            prev_stable_items.append(indented)

# Dual-channel retention policy:
#   - Always keep the newly released item first.
#   - Keep ONLY the single latest beta item (newer beta supersedes older betas; stable release
#     always preserves the latest beta item alongside itself when `max_items >= 2`).
#   - Fill remaining slots up to `max_items` with stable release history so the latest stable
#     item is NEVER evicted by a series of beta releases.
rendered_items: list[str] = [new_item_rendered]
if release_channel == "beta":
    for stable_item in prev_stable_items:
        if len(rendered_items) >= max_items:
            break
        rendered_items.append(stable_item)
else:
    if prev_beta_items and max_items >= 2:
        rendered_items.append(prev_beta_items[0])
    for stable_item in prev_stable_items:
        if len(rendered_items) >= max_items:
            break
        rendered_items.append(stable_item)

feed_xml = "\n".join([
    '<?xml version="1.0" encoding="utf-8"?>',
    '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">',
    "  <channel>",
    "    <title>RecognizeMe Updates</title>",
    "    <link>https://github.com/RyouDYFZ/RecognizeMe/releases</link>",
    "    <description>EdDSA-signed release updates for RecognizeMe.</description>",
    "    <language>en</language>",
    *rendered_items,
    "  </channel>",
    "</rss>",
    "",
])

# Fail closed on the "current generation wins" contract: the feed must contain
# exactly one item per sparkle:version, and the item for this build must carry
# THIS run's enclosure rather than a stale one retained from a previous attempt.
try:
    feed_root = ET.fromstring(feed_xml)
except ET.ParseError as exc:
    raise SystemExit(f"ERROR: generated appcast is not well-formed XML: {exc}")

feed_items = feed_root.findall("./channel/item")
feed_versions = [item_value(item, "version") for item in feed_items]
duplicates = sorted({v for v in feed_versions if feed_versions.count(v) > 1})
if duplicates:
    raise SystemExit(
        f"ERROR: generated appcast contains duplicate sparkle:version entries: {duplicates}"
    )

validate_ed25519_signature(pkg_sig)

target_items = [
    item
    for item in feed_items
    if item_value(item, "version") == build_version
]
if len(target_items) != 1:
    raise SystemExit(
        f"ERROR: generated appcast must contain exactly one item for build {build_version} "
        f"(found {len(target_items)})."
    )

target_enclosure = target_items[0].find("enclosure")
if (
    target_enclosure is None
    or target_enclosure.get("length", "") != str(pkg_length)
    or target_enclosure.get(f"{{{SPARKLE_NS}}}edSignature", "") != pkg_sig
):
    raise SystemExit(
        f"ERROR: the item for build {build_version} does not carry this run's enclosure; "
        "refusing to publish a stale enclosure."
    )

Path(output_xml).write_text(feed_xml, encoding="utf-8")
PY

echo "==> Signing appcast.xml with Sparkle EdDSA (SURequireSignedFeed=YES)..."
"$SIGN_UPDATE" ${SIGN_KEY_ARGS[@]+"${SIGN_KEY_ARGS[@]}"} --disable-signing-warning "$STAGED_XML"
"$SIGN_UPDATE" ${SIGN_KEY_ARGS[@]+"${SIGN_KEY_ARGS[@]}"} --verify "$STAGED_XML"

mv -f "$STAGED_XML" "$OUTPUT_PATH"

if [ -n "$METADATA_JSON_PATH" ]; then
    mkdir -p "$(dirname "$METADATA_JSON_PATH")"
    STAGED_META="$TEMP_DIR/appcast-metadata.json"
    PYTHONPATH="$(cd "$(dirname "$0")" && pwd)" python3 -B - "$STAGED_META" "$OUTPUT_PATH" "$PKG_LENGTH" "$PKG_ED_SIGNATURE" <<'PYMETA'
import json, sys
from pathlib import Path
from sparkle_history import validate_ed25519_signature

meta_path, appcast_path, pkg_len_str, ed_sig = sys.argv[1:]
validate_ed25519_signature(ed_sig)
pkg_len = int(pkg_len_str)
if pkg_len <= 0:
    raise SystemExit(f"ERROR: non-positive pkg_length: {pkg_len}")
Path(meta_path).write_text(
    json.dumps({"appcast_path": appcast_path, "pkg_length": pkg_len, "ed_signature": ed_sig}, indent=2) + "\n",
    encoding="utf-8",
)
PYMETA
    mv -f "$STAGED_META" "$METADATA_JSON_PATH"
fi

echo "SPARKLE_APPCAST_OK"
echo "  APPCAST_PATH=$OUTPUT_PATH"
echo "  PKG_LENGTH=$PKG_LENGTH"
echo "  SPARKLE_ED_SIGNATURE=$PKG_ED_SIGNATURE"
