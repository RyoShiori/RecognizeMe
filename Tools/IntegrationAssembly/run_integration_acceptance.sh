#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

# RecognizeMe Integration Assembly Real-Machine Acceptance Runner
# Uses the compiled Release RecognizeMe.app (non-sandboxed LSUIElement resident agent).
#
# Subcommands:
#   step0-400      Space-level probe with space level 400 (badge SPACE=400)
#   step0-0        Space-level probe with space level 0   (badge SPACE=0)
#   status         Print secret-free JSON status (permissions, templates, Keychain escrow, login item, spaces)
#   open-status    Launch RecognizeMe.app and open Minimal Status & Permissions window
#   run-agent      Launch RecognizeMe.app resident agent in foreground terminal with live logs (for success/failure/focus tests)
#   force-kill     Audit spaces -> launch agent -> wait for lock -> kill -9 -> audit spaces -> relaunch -> audit spaces
#   audit          Print live CGSCopySpaces(0xf) JSON
#   tail-events    Tail secret-free agent-events.jsonl

resolve_default_app() {
  local candidate
  for config in Release Debug; do
    for candidate in "$HOME"/Library/Developer/Xcode/DerivedData/RecognizeMe-*/Build/Products/"$config"/RecognizeMe.app; do
      if [[ -x "$candidate/Contents/MacOS/RecognizeMe" ]]; then
        printf '%s\n' "$candidate"
        return 0
      fi
    done
  done
  if [[ -x "/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe" ]]; then
    printf '%s\n' "/Applications/RecognizeMe.app"
    return 0
  fi
  return 1
}

resolve_debug_app() {
  local candidate
  for candidate in "$HOME"/Library/Developer/Xcode/DerivedData/RecognizeMe-*/Build/Products/Debug/RecognizeMe.app; do
    if [[ -x "$candidate/Contents/MacOS/RecognizeMe" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

APP_PATH="${RECOGNIZEME_APP:-$(resolve_default_app || true)}"
DEBUG_APP_PATH="${RECOGNIZEME_DEBUG_APP:-$(resolve_debug_app || true)}"
BIN="${APP_PATH:+$APP_PATH/Contents/MacOS/RecognizeMe}"
DEBUG_BIN="${DEBUG_APP_PATH:+$DEBUG_APP_PATH/Contents/MacOS/RecognizeMe}"
EVENT_LOG="$HOME/Library/Application Support/RecognizeMe/agent-events.jsonl"
MODE="${1:-help}"

if [[ "$MODE" == "step0-400" || "$MODE" == "step0-0" ]]; then
  if [[ -z "$DEBUG_BIN" || ! -x "$DEBUG_BIN" ]]; then
    echo "ERROR: '$MODE' requires a Debug build of RecognizeMe.app (--step0-probe is #if DEBUG only)." >&2
    echo "Build first: xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMe -configuration Debug build" >&2
    exit 1
  fi
  BIN="$DEBUG_BIN"
elif [[ -z "$BIN" || ! -x "$BIN" ]]; then
  echo "ERROR: Built RecognizeMe.app binary not found. Set RECOGNIZEME_APP=/path/to/RecognizeMe.app or build via Xcode."
  echo "Run: xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMe -configuration Release build"
  exit 1
fi

case "$MODE" in
  step0-400)
    echo ">>> [Step 0] Launching RecognizeMe Step-0 probe with SPACE=400."
    echo ">>> Press Ctrl+Cmd+Q to lock screen, verify island visibility with SPACE=400 badge, unlock, then press Ctrl+C."
    exec "$BIN" --step0-probe --space-level 400 --badge "SPACE=400"
    ;;
  step0-0)
    echo ">>> [Step 0] Launching RecognizeMe Step-0 probe with SPACE=0."
    echo ">>> Press Ctrl+Cmd+Q to lock screen, verify whether island with SPACE=0 badge is visible, unlock, then press Ctrl+C."
    exec "$BIN" --step0-probe --space-level 0 --badge "SPACE=0"
    ;;
  status)
    exec "$BIN" --status
    ;;
  open-status)
    echo ">>> Opening RecognizeMe.app (resident LSUIElement agent + Status & Permissions window)..."
    open "$APP_PATH"
    ;;
  run-agent)
    shift || true
    echo ">>> Running RecognizeMe resident agent (Ctrl+C to stop). Events archived to: $EVENT_LOG"
    exec "$BIN" --background "$@"
    ;;
  force-kill)
    echo "=== [Force-Kill Acceptance] 1. Baseline CGSCopySpaces ==="
    "$BIN" --audit-spaces | grep -E '"absoluteLevel"|"spaceID"' | paste - -
    echo "=== 2. Launching RecognizeMe resident agent in background ==="
    "$BIN" --background &
    AGENT_PID=$!
    sleep 1.5
    echo ">>> Agent PID=$AGENT_PID running. Press Ctrl+Cmd+Q to lock screen so island appears!"
    echo ">>> Once you see the island on lock screen (wait ~5s), this script will kill -9 PID=$AGENT_PID automatically..."
    sleep 8
    echo "=== 3. Sending kill -9 $AGENT_PID ==="
    kill -9 "$AGENT_PID" 2>/dev/null || true
    wait "$AGENT_PID" 2>/dev/null || true
    sleep 1
    echo "=== 4. Post-SIGKILL CGSCopySpaces ==="
    "$BIN" --audit-spaces | grep -E '"absoluteLevel"|"spaceID"' | paste - -
    echo "=== 5. Relaunching to verify stale ledger reclaim ==="
    "$BIN" --background &
    RELAUNCH_PID=$!
    sleep 1.5
    kill -TERM "$RELAUNCH_PID" 2>/dev/null || true
    wait "$RELAUNCH_PID" 2>/dev/null || true
    sleep 0.5
    echo "=== 6. Post-Clean-Exit CGSCopySpaces ==="
    POST_SPACES=$("$BIN" --audit-spaces)
    printf '%s\n' "$POST_SPACES" | grep -E '"absoluteLevel"|"spaceID"' | paste - - || true
    if printf '%s\n' "$POST_SPACES" | grep -q '"absoluteLevel" : 401'; then
      echo "FAIL: Leaked level-401 CGS space survived force-kill + relaunch cleanup!" >&2
      exit 1
    fi
    echo "PASS: Zero leaked level-401 CGS spaces after force-kill + relaunch."
    ;;
  audit)
    exec "$BIN" --audit-spaces
    ;;
  tail-events)
    touch "$EVENT_LOG"
    exec tail -n 30 -f "$EVENT_LOG"
    ;;
  *)
    echo "Usage: $0 {step0-400|step0-0|status|open-status|run-agent|force-kill|audit|tail-events}"
    exit 1
    ;;
esac
