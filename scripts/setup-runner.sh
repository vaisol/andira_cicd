#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# setup-runner.sh — registers the GitHub Actions self-hosted runner on this
# staging host AS A DOCKER CONTAINER (no systemd service, easy teardown).
#
# Usage:
#   RUNNER_TOKEN=<token from GitHub Settings → Actions → Runners → New>
#   OWNER=vaisol REPO=oca_wl ./scripts/setup-runner.sh
#
# The container gets: the docker socket (Nixpacks/buildx/Trivy), the SSH key
# read-only (the workflow's crane push tunnels through the prod instance),
# and a scratch workdir. Labels: self-hosted,linux,andira (matches the
# pipeline's runs-on).
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

OWNER="${OWNER:-vaisol}"
REPO="${REPO:-oca_wl}"
RUNNER_TOKEN="${RUNNER_TOKEN:-}"
RUNNER_DIR="${RUNNER_DIR:-$HOME/.actions-runner}"
RUNNER_NAME="${RUNNER_NAME:-andira-staging}"
RUNNER_IMAGE="myoung34/docker-github-actions-runner:latest"

command -v docker >/dev/null || { echo "docker not installed"; exit 1; }
[ -n "$RUNNER_TOKEN" ] || { echo "RUNNER_TOKEN unset — get one from GitHub Settings → Actions → Runners → New self-hosted runner"; exit 1; }
[ -f "$HOME/.ssh/REDACTED" ] || { echo "missing ~/.ssh/REDACTED (needed for the prod SSH tunnel)"; exit 1; }

mkdir -p "$RUNNER_DIR" && chmod 700 "$RUNNER_DIR"

docker rm -f "$RUNNER_NAME" >/dev/null 2>&1 || true
docker run -d --restart unless-stopped --name "$RUNNER_NAME" \
  -v "$RUNNER_DIR:/home/runner" \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$HOME/.ssh:/home/runner/.ssh:ro" \
  -e REPO_URL="https://github.com/$OWNER/$REPO" \
  -e RUNNER_NAME="$RUNNER_NAME" \
  -e RUNNER_TOKEN="$RUNNER_TOKEN" \
  -e RUNNER_WORKDIR=/tmp/runner \
  -e LABELS="self-hosted,linux,andira" \
  "$RUNNER_IMAGE"

echo "runner container started — verify registration:"
echo "  GitHub: Settings → Actions → Runners → '$RUNNER_NAME' Idle"
echo "  logs:   docker logs -f $RUNNER_NAME"
