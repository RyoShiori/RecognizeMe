#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the standalone lock-screen unlock-gate, reauth-clock, startup-policy, proximity & keychain verification suite (T1-T30).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-unlock-gate-build.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN="$WORK_DIR/verify_unlock_gate"

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN" app \
    "$ROOT/Tools/UnlockGateVerification/benchmark_pipeline.swift" \
    "$ROOT/Tools/UnlockGateVerification/verify_unlock_gate.swift"

echo "==> Running T1-T30 unlock-gate, reauth-clock, startup-policy, proximity, keychain & external-camera verification suite..."
"$BIN" "$@"
