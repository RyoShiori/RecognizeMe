#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the TemplateVault v2 dynamic observation evolution verification suite (T0-T10).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-evolution-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_evolution"
RUN_DIR="$WORK_DIR/run"
mkdir -p "$RUN_DIR"

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN" app \
    "$ROOT/Tools/TemplateEvolutionVerification/verify_evolution.swift"

echo "==> Running TemplateVault v2 dynamic observation verification suite (T0-T10)..."
"$BIN" \
    "$RUN_DIR" \
    "$ROOT/Resources/Models/calibration_lut.json"
