#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# -*- coding: utf-8 -*-
"""Full 40-language localization verifier for RecognizeMe.

Checks:
  1. Catalog schema & completeness (`Localizable.xcstrings` & `InfoPlist.xcstrings`):
     - Every key has ALL 40 macOS System Settings languages with `state == "translated"` and non-empty values.
     - Every key has `extractionState == "manual"`.
     - Format specifiers match strictly across every language vs `en`.
     - Typography rules: U+2026 ellipsis (no ASCII `...`); zh-Hans curly quotes (no `「」`)
       and no spaces between digits/format-ints and zh-Hans units (`分钟`, `次`, `份`, `厘米`).
  2. Project configuration parity:
     - `RecognizeMe.xcodeproj/project.xcproj` and `Packaging/RecognizeMeSettings-Info.plist`
       declare all 40 languages.
     - `RecognizeMe.xcodeproj/project.xcproj` sets `STRINGS_FILE_OUTPUT_ENCODING = binary`
       so Xcode never ships UTF-16LE XML `.strings` files with mismatched `encoding="UTF-8"`.
  3. Key cross-reference integrity & source-side literal hygiene:
     - 0 missing keys referenced in Swift; 0 unused/orphan keys in `Localizable.xcstrings`.
     - 0 `loc(en, zh)` helpers, 0 hardcoded user-visible UI literals, 0 non-comment CJK literals.
  4. Compiled bundle verification (`--verify-bundle <path>`, optional `--runtime-check`):
     - Every target bundle (`RecognizeMe.app`, `RecognizeMe.prefPane`) contains compiled
       `Localizable` tables (`<lang>.lproj/Localizable.strings` or `Localizable.loctable`)
       for all 40 languages in valid Apple binary property list (`bplist00`) format.
     - Every compiled table parses strictly via `plistlib.loads`, contains 100% of keys
       from `Localizable.xcstrings`, and has zero missing, empty, or raw-key (`val == key`) entries.
     - `.app` bundles additionally contain valid `bplist00` `InfoPlist` tables for all 40 languages.
     - With `--runtime-check`, macOS `Foundation` (`LocalizedStringResource` + `Bundle`) resolves
       all keys for `en` and `zh-Hans` (and enrollment keys across all 40 languages) with 0 raw keys.
"""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
LOCALIZABLE_PATH = REPO_ROOT / "RecognizeMeShared" / "Localizable.xcstrings"
INFOPLIST_PATH = REPO_ROOT / "RecognizeMe" / "InfoPlist.xcstrings"
PROJ_PATH = REPO_ROOT / "RecognizeMe.xcodeproj" / "project.xcproj"
PREFPANE_PLIST_PATH = REPO_ROOT / "Packaging" / "RecognizeMeSettings-Info.plist"

REQUIRED_LANGS = sorted([
    "ar", "ca", "cs", "da", "de", "el", "en", "en-AU", "en-GB", "es",
    "es-419", "fi", "fr", "fr-CA", "he", "hi", "hr", "hu", "id", "it",
    "ja", "ko", "ms", "nb", "nl", "pl", "pt-BR", "pt-PT", "ro", "ru",
    "sk", "sl", "sv", "th", "tr", "uk", "vi", "zh-HK", "zh-Hans", "zh-Hant",
])

FORMAT_SPEC_RE = re.compile(r"%(?:\d+\$)?[-+# 0]*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|L|z|t|j)?(?:\[[a-zA-Z]+\])?[@dDuUxXoOfeEgGcCsSpaAF]")


def normalize_format_specs(text: str) -> list[str]:
    return [re.sub(r"\[[a-zA-Z]+\]", "", s) for s in FORMAT_SPEC_RE.findall(text)]


KEY_NAME_RE = re.compile(r"^[a-z][a-zA-Z0-9]*(\.[a-z][a-zA-Z0-9]*)+$")
CJK_RE = re.compile(r"[\u4e00-\u9fff]")

errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


def verify_catalog(path: Path, *, enforce_semantic_key: bool):
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("sourceLanguage") != "en":
        fail(f"{path.name}: sourceLanguage must be 'en', got {data.get('sourceLanguage')!r}")

    strings = data.get("strings", {})
    checked_keys = 0

    for key, meta in strings.items():
        if not enforce_semantic_key and meta.get("extractionState") == "extracted_with_value":
            continue
        checked_keys += 1

        if enforce_semantic_key and not KEY_NAME_RE.match(key):
            fail(f"{path.name}: non-semantic key name {key!r}")

        if meta.get("extractionState") != "manual":
            fail(f"{path.name}[{key}]: extractionState must be 'manual'")

        locs = meta.get("localizations") or {}
        extra_langs = sorted(set(locs.keys()) - set(REQUIRED_LANGS))
        if extra_langs:
            fail(f"{path.name}[{key}]: unexpected languages {extra_langs}")

        en_val = ((locs.get("en") or {}).get("stringUnit") or {}).get("value", "")
        en_specs = normalize_format_specs(en_val)

        for lang in REQUIRED_LANGS:
            unit = (locs.get(lang) or {}).get("stringUnit") or {}
            val = unit.get("value", "")
            if unit.get("state") != "translated" or not val:
                fail(f"{path.name}[{key}][{lang}]: missing or untranslated")
                continue

            specs = normalize_format_specs(val)
            if specs != en_specs:
                fail(f"{path.name}[{key}][{lang}]: format specifier mismatch {specs} != EN {en_specs}")

            if "..." in val:
                fail(f"{path.name}[{key}][{lang}]: ASCII '...' found; use U+2026 ellipsis")

            if lang == "zh-Hans":
                if "「" in val or "」" in val:
                    fail(f"{path.name}[{key}][zh-Hans]: corner quotes 「」 found; use curly quotes “”")
                if re.search(r"(\d|%lld)\s+(分钟|次|份|厘米)", val):
                    fail(f"{path.name}[{key}][zh-Hans]: space between number and unit in {val!r}")

    total_units = checked_keys * len(REQUIRED_LANGS)
    print(f"{path.name}: {checked_keys} keys x {len(REQUIRED_LANGS)} langs = {total_units} units")
    return set(strings.keys())


def verify_project_localizations():
    proj_text = PROJ_PATH.read_text(encoding="utf-8")
    m = re.search(r'"supported"\s*:\s*\[(.*?)\]', proj_text, re.DOTALL)
    dev_m = re.search(r'"development"\s*:\s*"([^"]+)"', proj_text)
    if not m:
        fail("project.xcproj: could not parse localizations.supported")
    else:
        proj_langs = set(re.findall(r'"([^"]+)"', m.group(1)))
        if dev_m:
            proj_langs.add(dev_m.group(1))
        if sorted(proj_langs) != REQUIRED_LANGS:
            fail(f"project.xcproj: supported langs mismatch (missing={sorted(set(REQUIRED_LANGS)-proj_langs)}, extra={sorted(proj_langs-set(REQUIRED_LANGS))})")

    if not re.search(r'"STRINGS_FILE_OUTPUT_ENCODING"\s*:\s*"binary"', proj_text):
        fail('project.xcproj: must set "STRINGS_FILE_OUTPUT_ENCODING": "binary" to prevent UTF-16LE XML with encoding="UTF-8" mismatch')

    # Ensure all three targets' sandboxed Run Script phases explicitly declare every compiled .strings file
    # in input-paths (Xcode's user-script Seatbelt sandbox grants literal file reads, not directory subpaths).
    for lang in REQUIRED_LANGS:
        loc_input = f'"$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/{lang}.lproj/Localizable.strings"'
        if proj_text.count(loc_input) < 3:
            fail(f"project.xcproj: missing {loc_input} in Verify Compiled Localization Tables input-paths for all 3 targets")
        info_input = f'"$(TARGET_BUILD_DIR)/$(UNLOCALIZED_RESOURCES_FOLDER_PATH)/{lang}.lproj/InfoPlist.strings"'
        if proj_text.count(info_input) < 1:
            fail(f"project.xcproj: missing {info_input} in RecognizeMe Verify Compiled Localization Tables input-paths")

    plist_data = plistlib.loads(PREFPANE_PLIST_PATH.read_bytes())
    plist_langs = sorted(plist_data.get("CFBundleLocalizations") or [])
    if plist_langs != REQUIRED_LANGS:
        fail(f"RecognizeMeSettings-Info.plist: CFBundleLocalizations mismatch (missing={sorted(set(REQUIRED_LANGS)-set(plist_langs))}, extra={sorted(set(plist_langs)-set(REQUIRED_LANGS))})")


def strip_swift_comments(text: str) -> str:
    out = []
    i = 0
    n = len(text)
    in_string = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if text[i:i + 2] == "//":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if text[i:i + 2] == "/*":
            i += 2
            while i < n and text[i:i + 2] != "*/":
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def verify_swift_sources(catalog_keys: set[str]):
    swift_files = sorted(
        p
        for root in (
            REPO_ROOT / "RecognizeMe",
            REPO_ROOT / "RecognizeMeSettings",
            REPO_ROOT / "RecognizeMeSettingsUI",
            REPO_ROOT / "RecognizeMeSettingsApp",
            REPO_ROOT / "RecognizeMeShared",
        )
        for p in root.rglob("*.swift")
    )

    used_keys: set[str] = set()
    key_ref_re = re.compile(r'"([a-z][a-zA-Z0-9]*(?:\.[a-z][a-zA-Z0-9]*)+)"')
    loc_helper_re = re.compile(r"\b(?:model\.loc|self\.loc|func\s+loc)\s*\(")
    ui_literal_re = re.compile(
        r'\b(?:Text|Button|Toggle|Picker|LabeledContent|SecureField|confirmationDialog)\s*\(\s*"([^"]+)"'
        r'|\.help\s*\(\s*"([^"]+)"'
        r'|window\.title\s*=\s*"([^"]+)"'
    )

    for sf in swift_files:
        rel = sf.relative_to(REPO_ROOT)
        code = strip_swift_comments(sf.read_text(encoding="utf-8"))

        for m in key_ref_re.finditer(code):
            candidate = m.group(1)
            if candidate in catalog_keys:
                used_keys.add(candidate)

        for m in re.finditer(r'L10n\.(?:string|format)\(\s*"([^"]+)"', code):
            k = m.group(1)
            used_keys.add(k)
            if k not in catalog_keys:
                fail(f"{rel}: L10n references unknown key {k!r}")

        if loc_helper_re.search(code):
            fail(f"{rel}: legacy inline loc(en, zh) helper still present")

        for idx, line in enumerate(code.splitlines(), 1):
            if CJK_RE.search(line):
                fail(f"{rel}:{idx}: hardcoded Chinese text outside .xcstrings: {line.strip()}")

        for idx, line in enumerate(code.splitlines(), 1):
            if line.strip().startswith("#Preview"):
                continue
            for m in ui_literal_re.finditer(line):
                lit = next(g for g in m.groups() if g is not None)
                fail(f"{rel}:{idx}: hardcoded UI string literal {lit!r}")

    for k in sorted(catalog_keys - used_keys):
        fail(f"Localizable.xcstrings: unused/orphan key {k!r}")

    print(f"Swift sources scanned: {len(swift_files)} files, {len(used_keys)}/{len(catalog_keys)} keys referenced")


def load_expected_translations(path: Path, *, enforce_semantic_key: bool) -> dict[str, dict[str, str]]:
    """Returns `{lang: {key: expected_value}}` from an `.xcstrings` catalog."""
    data = json.loads(path.read_text(encoding="utf-8"))
    strings = data.get("strings", {})
    by_lang: dict[str, dict[str, str]] = {lang: {} for lang in REQUIRED_LANGS}
    for key, meta in strings.items():
        if not enforce_semantic_key and meta.get("extractionState") == "extracted_with_value":
            continue
        locs = meta.get("localizations") or {}
        for lang in REQUIRED_LANGS:
            val = ((locs.get(lang) or {}).get("stringUnit") or {}).get("value", "")
            by_lang[lang][key] = val
    return by_lang


def _parse_strict_binary_plist(file_path: Path, label: str) -> dict | None:
    if not file_path.is_file():
        fail(f"{label}: missing file {file_path}")
        return None
    raw = file_path.read_bytes()
    if len(raw) == 0:
        fail(f"{label}: empty file {file_path}")
        return None
    if not raw.startswith(b"bplist00"):
        bom = raw[:4].hex()
        if raw.startswith(b"\xff\xfe") or raw.startswith(b"\xfe\xff"):
            fail(
                f"{label}: {file_path.name} is UTF-16 (header={bom}) instead of Apple binary property list (bplist00); "
                f'set STRINGS_FILE_OUTPUT_ENCODING="binary" to avoid XML encoding="UTF-8" mismatch on macOS'
            )
        else:
            fail(f"{label}: {file_path.name} is not a binary property list (header={bom}; expected bplist00)")
        return None
    try:
        parsed = plistlib.loads(raw)
    except Exception as exc:
        fail(f"{label}: plistlib failed to parse {file_path.name}: {exc}")
        return None
    if not isinstance(parsed, dict):
        fail(f"{label}: expected dictionary in {file_path.name}, got {type(parsed).__name__}")
        return None
    return parsed


def _verify_compiled_table(
    bundle_path: Path,
    table_name: str,
    expected_by_lang: dict[str, dict[str, str]],
    *,
    forbid_raw_key_values: bool,
    strings_only: bool = False,
) -> int:
    resources_dir = bundle_path / "Contents" / "Resources"
    bundle_label = bundle_path.name

    verified_units = 0
    if not strings_only:
        loctable_path = resources_dir / f"{table_name}.loctable"
        if loctable_path.is_file():
            loctable = _parse_strict_binary_plist(loctable_path, f"{bundle_label}/{table_name}.loctable")
            if loctable is None:
                return 0
            for lang in REQUIRED_LANGS:
                table = loctable.get(lang)
                if not isinstance(table, dict):
                    fail(f"{bundle_label}/{table_name}.loctable: missing language '{lang}'")
                    continue
                expected = expected_by_lang[lang]
                for key, exp_val in expected.items():
                    actual = table.get(key)
                    if not isinstance(actual, str) or not actual:
                        fail(f"{bundle_label}/{table_name}.loctable[{lang}][{key}]: missing or empty value")
                    elif forbid_raw_key_values and actual == key:
                        fail(f"{bundle_label}/{table_name}.loctable[{lang}][{key}]: value equals raw key")
                    elif actual != exp_val:
                        fail(f"{bundle_label}/{table_name}.loctable[{lang}][{key}]: value mismatch ({actual!r} != {exp_val!r})")
                    else:
                        verified_units += 1
            return verified_units

    for lang in REQUIRED_LANGS:
        strings_path = resources_dir / f"{lang}.lproj" / f"{table_name}.strings"
        table = _parse_strict_binary_plist(strings_path, f"{bundle_label}/{lang}.lproj/{table_name}.strings")
        if table is None:
            continue
        expected = expected_by_lang[lang]
        for key, exp_val in expected.items():
            actual = table.get(key)
            if not isinstance(actual, str) or not actual:
                fail(f"{bundle_label}/{lang}.lproj/{table_name}.strings[{key}]: missing or empty value")
            elif forbid_raw_key_values and actual == key:
                fail(f"{bundle_label}/{lang}.lproj/{table_name}.strings[{key}]: value equals raw key")
            elif actual != exp_val:
                fail(f"{bundle_label}/{lang}.lproj/{table_name}.strings[{key}]: value mismatch ({actual!r} != {exp_val!r})")
            else:
                verified_units += 1
    return verified_units


def verify_compiled_bundle(
    bundle_path: Path,
    localizable_expected: dict[str, dict[str, str]],
    infoplist_expected: dict[str, dict[str, str]],
    *,
    strings_only: bool = False,
) -> None:
    if not bundle_path.is_dir():
        fail(f"Bundle not found: {bundle_path}")
        return
    resources_dir = bundle_path / "Contents" / "Resources"
    if not resources_dir.is_dir():
        fail(f"{bundle_path.name}: missing Contents/Resources directory")
        return

    loc_units = _verify_compiled_table(
        bundle_path,
        "Localizable",
        localizable_expected,
        forbid_raw_key_values=True,
        strings_only=strings_only,
    )
    info_summary = ""
    if bundle_path.name == "RecognizeMe.app":
        info_units = _verify_compiled_table(
            bundle_path,
            "InfoPlist",
            infoplist_expected,
            forbid_raw_key_values=False,
            strings_only=strings_only,
        )
        info_summary = f", InfoPlist={info_units} units"

    print(f"Compiled bundle verified: {bundle_path.name} (Localizable={loc_units} bplist00 units{info_summary})")


def verify_runtime_bundle_lookup(
    bundle_paths: list[Path],
    localizable_expected: dict[str, dict[str, str]],
) -> None:
    """Verifies actual macOS Foundation (`LocalizedStringResource` + `Bundle`) resolution on compiled bundles."""
    smoke_keys = [
        "enroll.tutorial.welcome.title",
        "enroll.tutorial.welcome.alternateTitle",
        "enroll.tutorial.welcome.alternateMessage",
        "enroll.tutorial.welcome.primaryButton",
        "enroll.tutorial.welcome.secondaryButton",
        "enroll.tutorial.howToSetUp.title",
        "enroll.tutorial.howToSetUp.message",
        "enroll.tutorial.howToSetUp.primaryButton",
        "enroll.waiting.status",
        "enroll.feedback.noFaceDetected.title",
        "enroll.feedback.noFaceDetected.subtitle",
        "pane.face.addFace",
        "pane.face.addAlternateFace",
    ]
    payload = {
        "bundles": [str(p.resolve()) for p in bundle_paths],
        "fullLocales": {
            "en": localizable_expected["en"],
            "zh-Hans": localizable_expected["zh-Hans"],
        },
        "allLangSmoke": {
            lang: {k: localizable_expected[lang][k] for k in smoke_keys}
            for lang in REQUIRED_LANGS
        },
    }

    swift_code = r'''
import Darwin
import Foundation

struct Payload: Decodable {
    let bundles: [String]
    let fullLocales: [String: [String: String]]
    let allLangSmoke: [String: [String: String]]
}

let jsonPath = CommandLine.arguments[1]
let data = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
let payload = try JSONDecoder().decode(Payload.self, from: data)
var failures: [String] = []
var totalChecked = 0

func checkLookup(
    bundle: Bundle,
    bundleDesc: LocalizedStringResource.BundleDescription,
    lang: String,
    key: String,
    expected: String,
    totalChecked: inout Int,
    failures: inout [String]
) {
    totalChecked += 1
    let res = LocalizedStringResource(
        String.LocalizationValue(stringLiteral: key),
        table: "Localizable",
        locale: Locale(identifier: lang),
        bundle: bundleDesc
    )
    let actual = String(localized: res)
    if actual == key || actual != expected {
        failures.append("\(bundle.bundleURL.lastPathComponent)[\(lang)][\(key)]: LSR got '\(actual)' expected '\(expected)'")
    }
    if let lprojPath = bundle.path(forResource: lang, ofType: "lproj"),
       let lprojBundle = Bundle(path: lprojPath) {
        let sentinel = "\u{0000}__MISS__\u{0000}"
        let direct = lprojBundle.localizedString(forKey: key, value: sentinel, table: "Localizable")
        if direct == sentinel || direct == key || direct != expected {
            failures.append("\(bundle.bundleURL.lastPathComponent)[\(lang)][\(key)]: NSBundle got '\(direct)' expected '\(expected)'")
        }
    }
}

for bundlePath in payload.bundles {
    guard let bundle = Bundle(path: bundlePath) else {
        failures.append("Could not open bundle at \(bundlePath)")
        continue
    }
    let desc = LocalizedStringResource.BundleDescription.atURL(bundle.bundleURL)
    for (lang, entries) in payload.fullLocales {
        for (key, expected) in entries {
            checkLookup(
                bundle: bundle,
                bundleDesc: desc,
                lang: lang,
                key: key,
                expected: expected,
                totalChecked: &totalChecked,
                failures: &failures
            )
        }
    }
    for (lang, entries) in payload.allLangSmoke {
        for (key, expected) in entries {
            checkLookup(
                bundle: bundle,
                bundleDesc: desc,
                lang: lang,
                key: key,
                expected: expected,
                totalChecked: &totalChecked,
                failures: &failures
            )
        }
    }
}

if !failures.isEmpty {
    for f in failures.prefix(30) {
        fputs("RUNTIME_LOC_FAIL: \(f)\n", stderr)
    }
    if failures.count > 30 {
        fputs("... and \(failures.count - 30) more\n", stderr)
    }
    exit(1)
}
print("Foundation runtime lookup verified: \(payload.bundles.count) bundle(s), \(totalChecked) lookups passed (0 raw keys).")
'''

    with tempfile.TemporaryDirectory(prefix="recognizeme-loc-rt-") as td:
        td_path = Path(td)
        json_file = td_path / "payload.json"
        swift_file = td_path / "check.swift"
        json_file.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        swift_file.write_text(swift_code, encoding="utf-8")
        proc = subprocess.run(
            ["xcrun", "swift", str(swift_file), str(json_file)],
            capture_output=True,
            text=True,
        )
        if proc.stdout.strip():
            print(proc.stdout.strip())
        if proc.returncode != 0:
            err_lines = [line for line in proc.stderr.splitlines() if line.strip()]
            if err_lines:
                for line in err_lines[:20]:
                    fail(line)
            else:
                fail(f"Foundation runtime localization check exited with status {proc.returncode}")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Verify RecognizeMe 40-language String Catalogs and compiled bundles.")
    parser.add_argument(
        "--verify-bundle",
        action="append",
        default=[],
        help="Path to a compiled .app or .prefPane bundle to verify (may be passed multiple times).",
    )
    parser.add_argument(
        "--skip-source-checks",
        action="store_true",
        help="Skip catalog/project/Swift source checks and validate only --verify-bundle targets.",
    )
    parser.add_argument(
        "--runtime-check",
        action="store_true",
        help="Run macOS Foundation (LocalizedStringResource + Bundle) runtime lookups on --verify-bundle targets.",
    )
    parser.add_argument(
        "--strings-only",
        action="store_true",
        help="Validate only <lang>.lproj/*.strings files without probing undeclared .loctable paths (for Xcode user script sandboxing).",
    )
    parser.add_argument(
        "--stamp",
        default=None,
        help="Optional output stamp file path to touch on success (for Xcode Run Script build phases).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)

    if not args.skip_source_checks:
        localizable_keys = verify_catalog(
            LOCALIZABLE_PATH,
            enforce_semantic_key=True,
        )
        verify_catalog(
            INFOPLIST_PATH,
            enforce_semantic_key=False,
        )
        verify_project_localizations()
        verify_swift_sources(localizable_keys)

    bundle_paths = [Path(p) for p in args.verify_bundle]
    if bundle_paths:
        localizable_expected = load_expected_translations(LOCALIZABLE_PATH, enforce_semantic_key=True)
        needs_infoplist = any(p.name == "RecognizeMe.app" for p in bundle_paths)
        infoplist_expected = (
            load_expected_translations(INFOPLIST_PATH, enforce_semantic_key=False)
            if needs_infoplist
            else {}
        )
        for bundle_path in bundle_paths:
            verify_compiled_bundle(
                bundle_path,
                localizable_expected,
                infoplist_expected,
                strings_only=args.strings_only,
            )
        if args.runtime_check and not errors:
            verify_runtime_bundle_lookup(bundle_paths, localizable_expected)
    elif args.runtime_check:
        fail("--runtime-check requires at least one --verify-bundle path")

    if errors:
        print(f"\nFAIL ({len(errors)} error(s)):")
        for e in errors[:40]:
            print(f"  - {e}")
        if len(errors) > 40:
            print(f"  ... and {len(errors) - 40} more")
        return 1

    if args.stamp:
        stamp_path = Path(args.stamp)
        stamp_path.parent.mkdir(parents=True, exist_ok=True)
        stamp_path.write_text("ok\n", encoding="utf-8")

    print("\nALL 40-LANGUAGE LOCALIZATION VERIFICATION CHECKS PASSED (0 errors).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
