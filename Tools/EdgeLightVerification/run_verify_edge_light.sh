#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the standalone Lock-Screen Edge Light verification suite (E1–E9) with -warnings-as-errors.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${1:-}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-edgelight-verify.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_edge_light"

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN" app \
    "$ROOT/Tools/EdgeLightVerification/verify_edge_light.swift"

echo "==> Running E1–E9 Lock-Screen Edge Light verification suite..."
if [[ -n "$OUT_DIR" ]]; then
    "$BIN" "$OUT_DIR"
else
    "$BIN"
fi
