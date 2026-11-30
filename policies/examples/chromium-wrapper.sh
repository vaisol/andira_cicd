#!/usr/bin/env bash
# chromium-wrapper.sh — the ONLY sanctioned launcher for headless Chromium.
# Enforces: no --no-sandbox, tmpfs profile, offline-first resolver.
set -euo pipefail

CHROME_BIN="${CHROME_BIN:-/usr/bin/chromium}"
PROFILE_DIR="$(mktemp -d /tmp/chrome-profile.XXXXXX)"
trap 'rm -rf "$PROFILE_DIR"' EXIT
chmod 700 "$PROFILE_DIR"

# fail closed: a --no-sandbox request aborts the task
for arg in "$@"; do
  if [[ "$arg" == *"no-sandbox"* ]]; then
    echo "FATAL: --no-sandbox is forbidden by policy" >&2
    exit 1
  fi
done

BASE_FLAGS=(
  --headless=new
  --disable-gpu
  --disable-software-rasterizer
  --no-first-run
  --no-default-browser-check
  --disable-sync
  --disable-extensions
  --disable-plugins
  --disable-background-networking
  --disable-component-update
  --disable-dev-shm-usage
  --disable-features=Translate,MediaRouter
  --user-data-dir="$PROFILE_DIR"
)

# offline inspection (default): DNS resolves nothing except localhost.
# Set ALLOW_NET=1 only for tasks explicitly granted egress by
# policies/egress-allowlist.md.
if [ "${ALLOW_NET:-0}" = "0" ]; then
  BASE_FLAGS+=(--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost")
fi

exec "$CHROME_BIN" "${BASE_FLAGS[@]}" "$@"
