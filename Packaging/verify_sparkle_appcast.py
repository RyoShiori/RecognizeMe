#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Strict verifier for RecognizeMe's dual-channel EdDSA-signed Sparkle 2 appcast.xml."""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
STABLE_SHORT_RE = re.compile(r"^([0-9]+)\.([0-9]+)(?:\.([0-9]+))?$")
BETA_SHORT_RE = re.compile(r"^([0-9]+)\.([0-9]+)(?:\.([0-9]+))?-beta\.([0-9]+)$")
SIGNATURE_COMMENT_RE = re.compile(r"<!--\s*sparkle-signatures:\s*[^>]+-->", flags=re.DOTALL)
DISALLOWED_XML_RE = re.compile(r"<!(?:DOCTYPE|ENTITY)\b", flags=re.IGNORECASE)


def fail(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_base_semver(short_ver: str) -> tuple[int, int, int]:
    m = BETA_SHORT_RE.match(short_ver) or STABLE_SHORT_RE.match(short_ver)
    if not m:
        fail(f"Unrecognized shortVersionString format: '{short_ver}'")
    return (int(m.group(1)), int(m.group(2)), int(m.group(3) or "0"))


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Verify Sparkle 2 dual-channel appcast.xml structure, channels, monotonicity, and EdDSA signature."
    )
    parser.add_argument("--appcast", required=True, help="Path to signed appcast.xml")
    parser.add_argument("--expected-version", required=True, help="Expected CFBundleVersion / sparkle:version")
    parser.add_argument("--expected-short-version", required=True, help="Expected sparkle:shortVersionString")
    parser.add_argument("--expected-channel", required=True, choices=["stable", "beta"])
    parser.add_argument("--expected-download-url", default="", help="Expected enclosure url for target item")
    parser.add_argument("--expected-length", default="", help="Expected enclosure byte length for target item")
    parser.add_argument("--expected-signature", default="", help="Expected enclosure sparkle:edSignature")
    parser.add_argument(
        "--require-both-channels",
        action="store_true",
        help="Fail unless appcast contains BOTH a stable (no channel) item and a beta channel item",
    )
    parser.add_argument(
        "--previous-appcast",
        default="",
        help="Optional previous appcast.xml to enforce strict global build-number monotonicity",
    )
    parser.add_argument("--sign-update", default="", help="Optional path to Sparkle sign_update binary")
    parser.add_argument("--ed-key-file", default="", help="Optional EdDSA private key file for sign_update --verify")
    parser.add_argument("--allow-http", action="store_true", help="Allow http:// enclosure URLs (tests only)")
    args = parser.parse_args()

    appcast_path = Path(args.appcast)
    if not appcast_path.is_file():
        fail(f"appcast.xml not found: {appcast_path}")

    raw_xml = appcast_path.read_text(encoding="utf-8")
    if not SIGNATURE_COMMENT_RE.search(raw_xml):
        fail("appcast.xml is missing trailing Sparkle EdDSA signature comment (`<!-- sparkle-signatures: ... -->`).")

    if args.sign_update:
        cmd = [args.sign_update]
        if args.ed_key_file:
            cmd.extend(["--ed-key-file", args.ed_key_file])
        cmd.extend(["--verify", str(appcast_path)])
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            fail(f"Sparkle sign_update --verify failed on {appcast_path}: {proc.stderr.strip() or proc.stdout.strip()}")

    clean_xml = SIGNATURE_COMMENT_RE.sub("", raw_xml)
    if DISALLOWED_XML_RE.search(clean_xml):
        fail("appcast.xml contains disallowed XML DOCTYPE/ENTITY declaration.")
    try:
        root = ET.fromstring(clean_xml)
    except ET.ParseError as exc:
        fail(f"appcast.xml XML parse error: {exc}")

    channel_el = root.find("channel")
    if channel_el is None:
        fail("appcast.xml missing <channel> element.")

    items = channel_el.findall("item")
    if not items:
        fail("appcast.xml contains zero <item> entries.")

    stable_items: list[dict[str, object]] = []
    beta_items: list[dict[str, object]] = []
    seen_versions: set[str] = set()
    matched_target: dict[str, object] | None = None

    for idx, item in enumerate(items):
        ver_el = item.find(f"{{{SPARKLE_NS}}}version")
        short_el = item.find(f"{{{SPARKLE_NS}}}shortVersionString")
        min_os_el = item.find(f"{{{SPARKLE_NS}}}minimumSystemVersion")
        chan_el = item.find(f"{{{SPARKLE_NS}}}channel")
        enc_el = item.find("enclosure")

        ver_str = ver_el.text.strip() if ver_el is not None and ver_el.text else ""
        short_str = short_el.text.strip() if short_el is not None and short_el.text else ""
        min_os_str = min_os_el.text.strip() if min_os_el is not None and min_os_el.text else ""
        chan_str = chan_el.text.strip() if chan_el is not None and chan_el.text else None

        if not ver_str or not ver_str.isdigit():
            fail(f"Item #{idx} has missing or non-numeric sparkle:version: '{ver_str}'")
        if ver_str in seen_versions:
            fail(f"Duplicate sparkle:version '{ver_str}' found in appcast.xml")
        seen_versions.add(ver_str)

        if not short_str:
            fail(f"Item #{idx} (version {ver_str}) missing sparkle:shortVersionString")
        if not min_os_str:
            fail(f"Item #{idx} (version {ver_str}) missing sparkle:minimumSystemVersion")
        if enc_el is None:
            fail(f"Item #{idx} (version {ver_str}) missing <enclosure>")

        enc_url = enc_el.attrib.get("url", "").strip()
        enc_len = enc_el.attrib.get("length", "").strip()
        enc_type = enc_el.attrib.get(f"{{{SPARKLE_NS}}}installationType", "").strip()
        enc_sig = enc_el.attrib.get(f"{{{SPARKLE_NS}}}edSignature", "").strip()

        if not enc_url:
            fail(f"Item #{idx} (version {ver_str}) enclosure missing url")
        if not args.allow_http and not enc_url.startswith("https://"):
            fail(f"Item #{idx} (version {ver_str}) enclosure url must use https://: {enc_url}")
        if not enc_len.isdigit() or int(enc_len) <= 0:
            fail(f"Item #{idx} (version {ver_str}) enclosure has invalid length '{enc_len}'")
        if enc_type != "package":
            fail(f"Item #{idx} (version {ver_str}) enclosure must set sparkle:installationType='package' (got '{enc_type}')")
        if not enc_sig:
            fail(f"Item #{idx} (version {ver_str}) enclosure missing sparkle:edSignature")

        # Strict channel vs shortVersionString consistency across the ENTIRE feed:
        if chan_str is not None:
            if chan_str != "beta":
                fail(f"Item #{idx} (version {ver_str}) uses unsupported sparkle:channel '{chan_str}'")
            if not BETA_SHORT_RE.match(short_str):
                fail(f"Beta-channel item #{idx} (version {ver_str}) must have -beta.<N> shortVersionString (got '{short_str}')")
        else:
            if not STABLE_SHORT_RE.match(short_str):
                fail(f"Default-channel (stable) item #{idx} (version {ver_str}) must NOT have prerelease suffix (got '{short_str}')")

        entry = {
            "version": ver_str,
            "build": int(ver_str),
            "short_version": short_str,
            "base_semver": parse_base_semver(short_str),
            "channel": chan_str,
            "url": enc_url,
            "length": enc_len,
            "signature": enc_sig,
        }
        if chan_str == "beta":
            beta_items.append(entry)
        else:
            stable_items.append(entry)

        if ver_str == args.expected_version:
            matched_target = entry

    if matched_target is None:
        fail(f"Expected item with sparkle:version='{args.expected_version}' not found in appcast.xml")

    expected_xml_channel = "beta" if args.expected_channel == "beta" else None
    if matched_target["channel"] != expected_xml_channel:
        fail(
            f"Target item {args.expected_version} has sparkle:channel={matched_target['channel']!r}, "
            f"expected {expected_xml_channel!r}"
        )
    if matched_target["short_version"] != args.expected_short_version:
        fail(
            f"Target item {args.expected_version} has shortVersionString={matched_target['short_version']!r}, "
            f"expected {args.expected_short_version!r}"
        )
    if args.expected_download_url and matched_target["url"] != args.expected_download_url:
        fail(
            f"Target item {args.expected_version} enclosure URL mismatch: "
            f"{matched_target['url']!r} != {args.expected_download_url!r}"
        )
    if args.expected_length and matched_target["length"] != args.expected_length:
        fail(
            f"Target item {args.expected_version} enclosure length mismatch: "
            f"{matched_target['length']!r} != {args.expected_length!r}"
        )
    if args.expected_signature and matched_target["signature"] != args.expected_signature:
        fail(f"Target item {args.expected_version} enclosure EdDSA signature mismatch")

    if len(beta_items) > 1:
        fail(f"appcast.xml must keep only the latest beta item (found {len(beta_items)} beta items).")

    if args.require_both_channels:
        if not stable_items:
            fail("appcast.xml must contain the latest stable (default-channel) item alongside beta.")
        if not beta_items:
            fail("appcast.xml must contain the latest beta-channel item alongside stable.")

    target_build = int(args.expected_version)
    target_base = parse_base_semver(args.expected_short_version)

    if args.previous_appcast:
        prev_path = Path(args.previous_appcast)
        if prev_path.is_file():
            prev_raw = prev_path.read_text(encoding="utf-8")
            prev_clean = SIGNATURE_COMMENT_RE.sub("", prev_raw)
            if DISALLOWED_XML_RE.search(prev_clean):
                fail(f"Previous appcast contains disallowed XML DOCTYPE/ENTITY ({prev_path}).")
            try:
                prev_root = ET.fromstring(prev_clean)
                prev_chan = prev_root.find("channel")
                if prev_chan is not None:
                    prev_builds: list[int] = []
                    for p_item in prev_chan.findall("item"):
                        p_ver_el = p_item.find(f"{{{SPARKLE_NS}}}version")
                        p_enc_el = p_item.find("enclosure")
                        p_ver = (
                            (p_ver_el.text.strip() if p_ver_el is not None and p_ver_el.text else "")
                            or (p_enc_el.attrib.get(f"{{{SPARKLE_NS}}}version", "").strip() if p_enc_el is not None else "")
                        )
                        if p_ver.isdigit():
                            prev_builds.append(int(p_ver))
                    if prev_builds and target_build <= max(prev_builds):
                        fail(
                            f"New build {target_build} ({args.expected_short_version}) must be strictly greater than "
                            f"previous max build {max(prev_builds)} in {prev_path}"
                        )
            except ET.ParseError as exc:
                fail(f"Previous appcast XML parse error ({prev_path}): {exc}")

    if args.expected_channel == "beta" and stable_items:
        latest_stable_build = max(int(it["build"]) for it in stable_items)
        if target_build <= latest_stable_build:
            fail(
                f"Beta build {target_build} ({args.expected_short_version}) must be strictly greater than "
                f"latest stable build {latest_stable_build} so opted-in users can receive the beta."
            )

    if args.expected_channel == "stable" and beta_items:
        for b in beta_items:
            b_base = b["base_semver"]
            b_build = int(b["build"])
            if b_base <= target_base and target_build <= b_build:
                fail(
                    f"Stable build {target_build} ({args.expected_short_version}) must be strictly greater than "
                    f"beta build {b_build} ({b['short_version']}) so beta users automatically return to stable."
                )

    print(
        f"APPCAST_VERIFY_OK channel={args.expected_channel} version={args.expected_short_version} "
        f"build={args.expected_version} stable_items={len(stable_items)} beta_items={len(beta_items)}"
    )


if __name__ == "__main__":
    main()
