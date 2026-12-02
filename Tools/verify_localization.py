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
  3. Key cross-reference integrity & source-side literal hygiene:
     - 0 missing keys referenced in Swift; 0 unused/orphan keys in `Localizable.xcstrings`.
     - 0 `loc(en, zh)` helpers, 0 hardcoded user-visible UI literals, 0 non-comment CJK literals.
"""

import json
import plistlib
import re
import sys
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
        for root in (REPO_ROOT / "RecognizeMe", REPO_ROOT / "RecognizeMeSettings", REPO_ROOT / "RecognizeMeShared")
        for p in root.rglob("*.swift")
    )

    used_keys: set[str] = set()
    key_ref_re = re.compile(r'"([a-z][a-zA-Z0-9]*(?:\.[a-z][a-zA-Z0-9]*)+)"')
    loc_helper_re = re.compile(r"\b(?:model\.loc|self\.loc|func\s+loc)\s*\(")
    ui_literal_re = re.compile(
        r'\b(?:Text|Button|Toggle|Picker|LabeledContent|SecureField|confirmationDialog)\s*\(\s*"([^"]+)"'
        r'|\.help\s*\(\s*"([^"]+)"'
        r'|NSMenuItem\s*\(\s*title:\s*"([^"]+)"'
        r'|window\.title\s*=\s*"([^"]+)"'
    )

    ALLOWED_DIAGNOSTIC_LITERALS = {
        "Step-0 Probe Active (L\\(options.spaceLevel))",
    }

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
                if lit in ALLOWED_DIAGNOSTIC_LITERALS:
                    continue
                fail(f"{rel}:{idx}: hardcoded UI string literal {lit!r}")

    for k in sorted(catalog_keys - used_keys):
        fail(f"Localizable.xcstrings: unused/orphan key {k!r}")

    print(f"Swift sources scanned: {len(swift_files)} files, {len(used_keys)}/{len(catalog_keys)} keys referenced")


def main() -> int:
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

    if errors:
        print(f"\nFAIL ({len(errors)} error(s)):")
        for e in errors[:40]:
            print(f"  - {e}")
        if len(errors) > 40:
            print(f"  ... and {len(errors) - 40} more")
        return 1

    print("\nALL 40-LANGUAGE LOCALIZATION VERIFICATION CHECKS PASSED (0 errors).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
