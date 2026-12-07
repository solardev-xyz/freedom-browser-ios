#!/usr/bin/env bash
# Cross-stack openlv E2E: boots the desktop-host harness from the
# freedom-browser repo (local MQTT broker + Chromium host page), then
# runs OpenLVHarnessTests in the iOS simulator against it. The simulator
# shares the Mac's loopback, so everything meets at 127.0.0.1.
#
# Overrides: FREEDOM_BROWSER_DIR (sibling checkout by default),
# OPENLV_HARNESS_PORT (8798), OPENLV_SIM_NAME (iPhone 17).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BROWSER_REPO="${FREEDOM_BROWSER_DIR:-$(cd "$SCRIPT_DIR/../../../freedom-browser" && pwd)}"
PORT="${OPENLV_HARNESS_PORT:-8798}"
SIM_NAME="${OPENLV_SIM_NAME:-iPhone 17}"

if [[ ! -f "$BROWSER_REPO/scripts/openlv-ios-harness.js" ]]; then
  echo "freedom-browser checkout with the openlv harness not found at $BROWSER_REPO" >&2
  echo "(set FREEDOM_BROWSER_DIR to a checkout on main: harness and bundle speak openlv 0.2.0)" >&2
  exit 1
fi

OPENLV_HARNESS_PORT="$PORT" node "$BROWSER_REPO/scripts/openlv-ios-harness.js" &
HARNESS_PID=$!

# Local chain for the broadcast test: chain-id 100 so the wallet treats
# it as Gnosis; anvil prefunds the hardhat accounts the tests sign with.
ANVIL_PID=""
ANVIL_URL=""
if command -v anvil >/dev/null 2>&1; then
  anvil --chain-id 100 --port 8545 --silent &
  ANVIL_PID=$!
  ANVIL_URL="http://127.0.0.1:8545"
else
  echo "anvil not found — skipping the broadcast test" >&2
fi

trap 'kill "$HARNESS_PID" 2>/dev/null || true; [ -n "$ANVIL_PID" ] && kill "$ANVIL_PID" 2>/dev/null || true' EXIT

echo "waiting for the harness session URI on port $PORT ..."
for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$PORT/uri" 2>/dev/null | grep -q 'openlv://'; then
    break
  fi
  sleep 1
done
curl -fsS "http://127.0.0.1:$PORT/uri" | grep -q 'openlv://' || {
  echo "harness never produced a session URI" >&2
  exit 1
}

cd "$SCRIPT_DIR/../Freedom"
env TEST_RUNNER_OPENLV_HARNESS_URL="http://127.0.0.1:$PORT" \
  TEST_RUNNER_OPENLV_ANVIL_URL="$ANVIL_URL" xcodebuild test \
  -project Freedom.xcodeproj \
  -scheme Freedom \
  -destination "platform=iOS Simulator,name=$SIM_NAME" \
  -only-testing:FreedomTests/OpenLVHarnessTests
