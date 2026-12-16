#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-als-presence.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

VERIFY_BIN="$TMP_DIR/verify_als_presence"
COLLECTOR_BIN="$TMP_DIR/als_scene_collector"

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" \
    "$VERIFY_BIN" app \
    "$ROOT/Tools/ALSPresenceVerification/verify_als_presence.swift" &
PID_VERIFY=$!

bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" \
    "$COLLECTOR_BIN" app \
    "$ROOT/Tools/ALSPresenceVerification/als_scene_collector.swift" &
PID_COLLECTOR=$!

wait "$PID_VERIFY"
wait "$PID_COLLECTOR"

echo "==> Running als_scene_collector --verify-readability..."
"$COLLECTOR_BIN" --verify-readability

if [[ "${1:-}" == "--export-logs-dir" && -n "${2:-}" ]]; then
    echo "==> Capturing 10s live hardware AppleSPUVD6286 CIE XYZ baseline..."
    "$COLLECTOR_BIN" --capture-live 10 --label using_computer --output "$2/hardware_live_als_xyz.jsonl"
fi

echo "==> Running verify_als_presence..."
"$VERIFY_BIN" "$@"
