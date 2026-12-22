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

from sparkle_history import (
    DISALLOWED_XML_RE,
    SPARKLE_NS,
    item_value,
    previous_items,
    validate_ed25519_signature,
)

STABLE_SHORT_RE = re.compile(r"^([0-9]+)\.([0-9]+)(?:\.([0-9]+))?$")
BETA_SHORT_RE = re.compile(r"^([0-9]+)\.([0-9]+)(?:\.([0-9]+))?-beta\.([0-9]+)$")
SIGNATURE_COMMENT_RE = re.compile(r"<!--\s*sparkle-signatures:\s*[^>]+-->", flags=re.DOTALL)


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
        "--expected-hardware-requirements",
        default="",
        help="Expected sparkle:hardwareRequirements comma-separated set on target item, or 'none' to forbid it",
    )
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

    if args.expected_signature:
        try:
            validate_ed25519_signature(args.expected_signature)
        except ValueError as exc:
            fail(f"--expected-signature invalid: {exc}")

    for idx, item in enumerate(items):
        chan_el = item.find(f"{{{SPARKLE_NS}}}channel")
        enc_el = item.find("enclosure")

        ver_str = item_value(item, "version")
        short_str = item_value(item, "shortVersionString")
        min_os_str = item_value(item, "minimumSystemVersion")
        chan_str = chan_el.text.strip() if chan_el is not None and chan_el.text else None
        hw_raw = item.findtext(f"{{{SPARKLE_NS}}}hardwareRequirements")
        hw_str = hw_raw.strip() if hw_raw is not None and hw_raw.strip() else None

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
        enc_sig = enc_el.attrib.get(f"{{{SPARKLE_NS}}}edSignature", "")

        if not enc_url:
            fail(f"Item #{idx} (version {ver_str}) enclosure missing url")
        if not args.allow_http and not enc_url.startswith("https://"):
            fail(f"Item #{idx} (version {ver_str}) enclosure url must use https://: {enc_url}")
        if not enc_len.isdigit() or int(enc_len) <= 0:
            fail(f"Item #{idx} (version {ver_str}) enclosure has invalid length '{enc_len}'")
        if enc_type != "package":
            fail(f"Item #{idx} (version {ver_str}) enclosure must set sparkle:installationType='package' (got '{enc_type}')")
        try:
            validate_ed25519_signature(enc_sig)
        except ValueError as exc:
            fail(f"Item #{idx} (version {ver_str}) enclosure invalid sparkle:edSignature: {exc}")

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
            "hardware_requirements": hw_str,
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
    if args.expected_hardware_requirements:
        actual_hw_raw = matched_target["hardware_requirements"]
        if args.expected_hardware_requirements == "none":
            if actual_hw_raw is not None:
                fail(
                    f"Target item {args.expected_version} must NOT declare sparkle:hardwareRequirements "
                    f"(got {actual_hw_raw!r})"
                )
        else:
            expected_hw_set = {
                tok.strip() for tok in args.expected_hardware_requirements.split(",") if tok.strip()
            }
            actual_hw_set = (
                {tok.strip() for tok in str(actual_hw_raw).split(",") if tok.strip()}
                if actual_hw_raw is not None
                else set()
            )
            if actual_hw_set != expected_hw_set:
                fail(
                    f"Target item {args.expected_version} sparkle:hardwareRequirements mismatch: "
                    f"{sorted(actual_hw_set)!r} != {sorted(expected_hw_set)!r}"
                )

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
        prior_max = max(int(item_value(item, "version")) for item in previous_items(args.previous_appcast))
        if target_build <= prior_max:
            fail(f"New build {target_build} must be strictly greater than previous max build {prior_max}")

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
