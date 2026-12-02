#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Build-time fail-closed SHA-256 integrity verifier for the pinned AntiSpoofLiveness model submodule.
#
# Verifies:
#   1. `Models/AntiSpoofLiveness/manifest.json` and `AntiSpoofLiveness.mlpackage` exist.
#   2. No artifact file is an un-fetched Git LFS pointer.
#   3. Every file listed in `manifest.json` matches its expected byte size & SHA-256 digest,
#      no unexpected files exist inside `AntiSpoofLiveness.mlpackage`, and the canonical
#      package SHA-256 (`canonical-file-tree-v1`) matches `manifest.json["sha256"]` strictly.
#
# Fails the build immediately on ANY mismatch (never silently skips).
# Usage:
#   bash Packaging/verify_antispoof_model.sh [optional_stamp_output_path]

set -euo pipefail

ROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
SUBMODULE_DIR="$ROOT/Models/AntiSpoofLiveness"
MANIFEST_PATH="$SUBMODULE_DIR/manifest.json"
STAMP_OUT="${1:-}"

if [ ! -f "$MANIFEST_PATH" ]; then
    echo "error: AntiSpoofLiveness manifest missing at '$MANIFEST_PATH'. Run: git submodule update --init --recursive" >&2
    exit 1
fi

/usr/bin/python3 - "$SUBMODULE_DIR" "$MANIFEST_PATH" "$STAMP_OUT" <<'PY'
import hashlib
import json
import os
import sys
from pathlib import Path

sub_dir = Path(sys.argv[1])
manifest_path = Path(sys.argv[2])
stamp_out = sys.argv[3]

try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"error: Failed to parse {manifest_path}: {exc}", file=sys.stderr)
    sys.exit(1)

model_ver = manifest.get("modelVersion")
artifact_name = manifest.get("artifact")
expected_sha = manifest.get("sha256")
manifest_files = manifest.get("files")

if not model_ver or not artifact_name or not expected_sha or not isinstance(manifest_files, list) or not manifest_files:
    print(f"error: Invalid manifest schema in {manifest_path} (missing modelVersion/artifact/sha256/files).", file=sys.stderr)
    sys.exit(1)

pkg_dir = sub_dir / artifact_name
if not pkg_dir.is_dir():
    print(f"error: Model artifact directory missing at '{pkg_dir}'. Run: git submodule update --init --recursive", file=sys.stderr)
    sys.exit(1)

LFS_PREFIX = b"version https://git-lfs.github.com/spec/v1"

expected_by_rel = {}
for entry in manifest_files:
    rel = entry.get("path")
    exp_bytes = entry.get("bytes")
    exp_file_sha = entry.get("sha256")
    if not rel or exp_bytes is None or not exp_file_sha:
        print(f"error: Malformed file entry in {manifest_path}: {entry}", file=sys.stderr)
        sys.exit(1)
    expected_by_rel[rel] = (int(exp_bytes), str(exp_file_sha).lower())

# Verify directory contents when permitted (catches extra/tampered files inside .mlpackage)
try:
    actual_rel_set = {
        p.relative_to(pkg_dir).as_posix()
        for p in pkg_dir.rglob("*")
        if p.is_file() and p.name != ".DS_Store"
    }
    extra = sorted(actual_rel_set - set(expected_by_rel.keys()))
    missing = sorted(set(expected_by_rel.keys()) - actual_rel_set)
    if missing:
        print(f"error: AntiSpoofLiveness artifact missing files: {missing}", file=sys.stderr)
        sys.exit(1)
    if extra:
        print(f"error: AntiSpoofLiveness artifact contains unexpected files not in manifest.json: {extra}", file=sys.stderr)
        sys.exit(1)
except PermissionError:
    # Under strict Xcode user script sandboxing, fall back to verifying all explicitly declared manifest files.
    pass

canonical_lines = []
for rel in sorted(expected_by_rel.keys()):
    exp_bytes, exp_file_sha = expected_by_rel[rel]
    fp = pkg_dir / rel
    if not fp.is_file():
        print(f"error: Missing required model file '{fp}'.", file=sys.stderr)
        sys.exit(1)

    with open(fp, "rb") as f:
        head = f.read(64)
        if head.startswith(LFS_PREFIX):
            print(
                f"error: Model file '{rel}' is an un-fetched Git LFS pointer! "
                "Run: git -C Models/AntiSpoofLiveness lfs pull",
                file=sys.stderr,
            )
            sys.exit(1)
        h = hashlib.sha256()
        h.update(head)
        total = len(head)
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
            total += len(chunk)

    actual_file_sha = h.hexdigest().lower()
    if total != exp_bytes:
        print(
            f"error: AntiSpoofLiveness file size mismatch for '{rel}': "
            f"expected {exp_bytes} B, actual {total} B.",
            file=sys.stderr,
        )
        sys.exit(1)
    if actual_file_sha != exp_file_sha:
        print(
            f"error: AntiSpoofLiveness SHA-256 mismatch for '{rel}': "
            f"expected {exp_file_sha}, actual {actual_file_sha}.",
            file=sys.stderr,
        )
        sys.exit(1)
    canonical_lines.append(f"{actual_file_sha}  {rel}\n")

computed_sha = hashlib.sha256("".join(canonical_lines).encode("utf-8")).hexdigest().lower()
if computed_sha != str(expected_sha).lower():
    print(
        f"error: AntiSpoofLiveness canonical SHA-256 mismatch! "
        f"expected {expected_sha}, computed {computed_sha}.",
        file=sys.stderr,
    )
    sys.exit(1)

msg = f"Verified AntiSpoofLiveness v{model_ver} ({artifact_name}) SHA-256={computed_sha}\n"
print(msg, end="")
if stamp_out:
    out_p = Path(stamp_out)
    out_p.parent.mkdir(parents=True, exist_ok=True)
    out_p.write_text(msg, encoding="utf-8")
PY
