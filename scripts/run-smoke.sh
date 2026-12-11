#!/usr/bin/env bash
# run-smoke.sh — Local smoke test runner for fast feedback before pushing.
#
# Runs the critical-path test subset on the simulator:
#   iOS: volume invariants, sleep timer math, import guard, watch connectivity,
#        playlist schema migration, checksum
#   watchOS: sync hardening, crown volume detents
#
# Usage:
#   ./scripts/run-smoke.sh           # run both iOS + watchOS smoke
#   ./scripts/run-smoke.sh ios        # iOS only
#   ./scripts/run-smoke.sh watch      # watchOS only
#
# Prerequisites: Xcode installed, simulators available.

set -euo pipefail

PROJECT="Audara.xcodeproj"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

cd "$PROJECT_ROOT"

# ── Helpers ──────────────────────────────────────────────────────────

resolve_destination() {
  local scheme="$1"
  local platform="$2"
  local preferred="$3"

  # Try preferred simulator name
  local dest
  dest=$(xcodebuild \
    -project "$PROJECT" \
    -scheme "$scheme" \
    -showdestinations 2>/dev/null \
    | grep -m1 "$preferred" \
    | sed 's/^ *//' || true)

  if [ -n "$dest" ]; then
    echo "platform=${platform},name=${preferred}"
  else
    echo "generic/platform=${platform}"
  fi
}

run_ios_smoke() {
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "  iOS Smoke Tests"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  local dest
  dest=$(resolve_destination "Audara" "iOS Simulator" "iPhone 16 Pro")
  echo "Destination: $dest"
  echo ""

  xcodebuild test \
    -project "$PROJECT" \
    -scheme "Audara" \
    -destination "$dest" \
    -configuration Debug \
    -only-testing:"AudaraTests/AudioManagerVolumeModeTests" \
    -only-testing:"AudaraTests/SleepTimerMathTests" \
    -only-testing:"AudaraTests/AudiobookImportServiceTests" \
    -only-testing:"AudaraTests/WatchConnectivityManagerTests" \
    -only-testing:"AudaraTests/PlaylistWatchSyncMigrationTests" \
    -only-testing:"AudaraTests/ChecksumHelperTests" \
    CODE_SIGNING_ALLOWED=NO \
    | xcpretty --color && echo "iOS smoke tests passed." || {
      echo "iOS smoke tests FAILED."
      return 1
    }
}

run_watch_smoke() {
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "  watchOS Smoke Tests"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  local dest
  dest=$(resolve_destination "AudaraWatchApp Watch App" "watchOS Simulator" "Apple Watch Series 10 (46mm)")
  echo "Destination: $dest"
  echo ""

  xcodebuild test \
    -project "$PROJECT" \
    -scheme "AudaraWatchApp Watch App" \
    -destination "$dest" \
    -configuration Debug \
    -only-testing:"AudaraWatchApp Watch AppTests/WatchSyncHardeningTests" \
    -only-testing:"AudaraWatchApp Watch AppTests/AudaraWatchApp_Watch_AppTests" \
    CODE_SIGNING_ALLOWED=NO \
    | xcpretty --color && echo "watchOS smoke tests passed." || {
      echo "watchOS smoke tests FAILED."
      return 1
    }
}

# ── Main ─────────────────────────────────────────────────────────────

TARGET="${1:-all}"
EXIT_CODE=0

case "$TARGET" in
  ios)
    run_ios_smoke || EXIT_CODE=1
    ;;
  watch)
    run_watch_smoke || EXIT_CODE=1
    ;;
  all)
    run_ios_smoke || EXIT_CODE=1
    echo ""
    run_watch_smoke || EXIT_CODE=1
    ;;
  *)
    echo "Usage: $0 [ios|watch|all]"
    exit 1
    ;;
esac

echo ""
if [ "$EXIT_CODE" -eq 0 ]; then
  echo "All smoke tests passed."
else
  echo "Some smoke tests failed."
fi
exit "$EXIT_CODE"
