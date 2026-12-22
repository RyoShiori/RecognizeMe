#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Compiles and executes the Platform Compatibility Verification suite (P1-P8) across arm64 and x86_64,
# plus a compile-only x86_64 check for the Settings UI / PrefPane source set.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/recognizeme-platform-compat-verify.XXXXXXXXXX")"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

BIN_ARM64="$WORK_DIR/verify_platform_compat_arm64"
BIN_X86_64="$WORK_DIR/verify_platform_compat_x86_64"
BIN_SETTINGS_X86_64="$WORK_DIR/verify_settings_x86_64"

echo "==> [1/3] Compiling arm64 app verification binary..."
SUITE_ARCH=arm64 bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN_ARM64" app \
    "$ROOT/Tools/PlatformCompatibilityVerification/verify_platform_compat.swift"

echo "==> [2/3] Cross-compiling x86_64 app verification binary..."
SUITE_ARCH=x86_64 bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN_X86_64" app \
    "$ROOT/Tools/PlatformCompatibilityVerification/verify_platform_compat.swift"

echo "==> [3/3] Cross-compiling x86_64 settings source set (compile-only verification)..."
SUITE_ARCH=x86_64 bash "$ROOT/Tools/SharedTestSupport/compile_suite.sh" "$BIN_SETTINGS_X86_64" settings \
    "$ROOT/RecognizeMeSettings/RecognizeMePrefPane.swift" \
    "$ROOT/Tools/DualHostSettingsVerification/verify_dual_host.swift"

echo ""
echo "==> Running P1-P8 on native arm64..."
"$BIN_ARM64" "$@"

echo ""
if arch -x86_64 /usr/bin/true >/dev/null 2>&1; then
    echo "==> Running P1-P8 under Rosetta 2 (arch -x86_64)..."
    arch -x86_64 "$BIN_X86_64" "$@"
else
    echo "==> [SKIP] Rosetta 2 not available on this host; x86_64 compile-only verification passed."
fi
