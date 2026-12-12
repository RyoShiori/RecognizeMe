#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the core security & boundary regression suite (S1-S7).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-core-sec-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_core_security"

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN" app \
    "$ROOT/Tools/CoreSecurityVerification/verify_core_security.swift"

echo "==> Running S1-S9 core security, external-camera & diagnostics verification suite..."
"$BIN" "$ROOT/RecognizeMeShared/Localizable.xcstrings"
