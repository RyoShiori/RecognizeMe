#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# Single compile entry point for every verification suite, so no suite keeps a hand-maintained
# source list that silently drifts from the app (a missing file used to break EdgeLight).
#
# Usage: [SUITE_ARCH=arm64|x86_64] compile_suite.sh <output-binary> <app|settings|none> [extra swiftc args / .swift files...]
#   SUITE_ARCH Target architecture slice (`arm64` default, or `x86_64` for cross-compile / Rosetta tests).
#   app       RecognizeMeShared + every agent source except the @main entry and the Sparkle
#             controller (which needs the Sparkle framework), plus Tools/SharedTestSupport.
#   settings  RecognizeMeShared + RecognizeMeSettingsUI.
#   none      Only the extra arguments.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="$1"
SET="$2"
shift 2

SOURCES=()
case "$SET" in
    app)
        while IFS= read -r f; do SOURCES+=("$f"); done < <(
            find "$ROOT/RecognizeMeShared" "$ROOT/RecognizeMe" "$ROOT/Tools/SharedTestSupport" -name '*.swift' \
                ! -name RecognizeMeApp.swift ! -name SparkleUpdateController.swift | sort)
        ;;
    settings)
        while IFS= read -r f; do SOURCES+=("$f"); done < <(
            find "$ROOT/RecognizeMeShared" "$ROOT/RecognizeMeSettingsUI" -name '*.swift' | sort)
        ;;
    none) ;;
    *) echo "compile_suite.sh: unknown source set '$SET'" >&2; exit 2 ;;
esac

echo "==> Compiling $(basename "$BIN") (with -warnings-as-errors)..."
xcrun swiftc \
    -O \
    -swift-version 6 \
    -default-isolation=MainActor \
    -enable-upcoming-feature MemberImportVisibility \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -warnings-as-errors \
    -parse-as-library \
    -target "${SUITE_ARCH:-arm64}-apple-macos15.0" \
    ${SOURCES[@]+"${SOURCES[@]}"} \
    "$@" \
    -o "$BIN"
