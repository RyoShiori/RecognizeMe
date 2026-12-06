#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail

# Helper script to run physical lock-screen experiments & test scenarios on this Mac.
# Usage:
#   ./run_lockscreen_experiments.sh step0-400        # Launch Space=400 probe (then press Ctrl+Cmd+Q to lock)
#   ./run_lockscreen_experiments.sh step0-0          # Launch Space=0 probe (then press Ctrl+Cmd+Q to lock)
#   ./run_lockscreen_experiments.sh success          # Lock -> expand -> authenticating -> success checkmark/unlock -> retract
#   ./run_lockscreen_experiments.sh failure-carousel # Lock -> expand -> authenticating -> shake -> 5.5s carousel
#   ./run_lockscreen_experiments.sh yield            # Lock -> expand -> failure -> yield retract
#   ./run_lockscreen_experiments.sh crash-test       # Lock -> expand -> deliberate SIGABRT after 2s (verify native unlock unaffected)
#   ./run_lockscreen_experiments.sh desktop-demo     # Live desktop preview of failure-carousel without locking
#   ./run_lockscreen_experiments.sh audit            # Print live CGSCopySpaces audit

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DRIVERS_DIR="${DRIVERS_DIR:-$ROOT/build/LockScreenDrivers}"
MODE="${1:-help}"

case "$MODE" in
  step0-400)
    echo ">>> Launching Step 0 probe: SPACE=400 (press Ctrl+Cmd+Q to lock and verify island visibility; Ctrl+C to stop)"
    exec "$DRIVERS_DIR/LockScreenIsland-Space400.app/Contents/MacOS/LockScreenIsland-Space400" --scenario step0
    ;;
  step0-0)
    echo ">>> Launching Step 0 probe: SPACE=0 (press Ctrl+Cmd+Q to lock and verify whether island is visible; Ctrl+C to stop)"
    exec "$DRIVERS_DIR/LockScreenIsland-Space0.app/Contents/MacOS/LockScreenIsland-Space0" --scenario step0
    ;;
  authenticating)
    echo ">>> Launching Continuous Scanning (持续扫描人脸). Lock screen (Ctrl+Cmd+Q) to trigger; Ctrl+C to exit."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --scenario authenticating
    ;;
  edge-light)
    echo ">>> Launching Edge Light + Notch Island (CGS Space 401). Lock screen (Ctrl+Cmd+Q) to trigger; Ctrl+C to exit."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --scenario edge-light
    ;;
  success)
    echo ">>> Launching Scenario A (展开→识别中→成功收回). Lock screen (Ctrl+Cmd+Q) to trigger; Ctrl+C to exit."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --scenario success
    ;;
  failure-carousel)
    echo ">>> Launching Scenario B (展开→失败抖动→5.5s轮播). Lock screen (Ctrl+Cmd+Q) to trigger; Ctrl+C to exit."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --scenario failure-carousel
    ;;
  yield)
    echo ">>> Launching Yield scenario (失败让位收回). Lock screen (Ctrl+Cmd+Q) to trigger; Ctrl+C to exit."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --scenario yield
    ;;
  crash-test)
    echo ">>> Launching Crash Test (锁屏后 2s 主动 abort()). Lock screen (Ctrl+Cmd+Q) to verify native password unlock is unaffected."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --scenario crash-test
    ;;
  desktop-demo)
    echo ">>> Launching live desktop preview (failure-carousel). Press Ctrl+C to stop."
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --immediate --scenario failure-carousel
    ;;
  audit)
    exec "$DRIVERS_DIR/LockScreenIslandDriver.app/Contents/MacOS/LockScreenIslandDriver" --audit-spaces
    ;;
  *)
    echo "Usage: $0 {step0-400|step0-0|success|failure-carousel|yield|crash-test|desktop-demo|audit}"
    exit 1
    ;;
esac
