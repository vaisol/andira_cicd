#!/usr/bin/env bash
# kube-tunnel.sh — SSH tunnel for the prod cluster kube API (port 6443).
# The kubeconfig (.secrets/kubeconfig-prod.yaml) points at 127.0.0.1:6443;
# all kubectl/argocd-rollouts operations run through this tunnel, so the
# kube API needs no inbound rule on the instance security list.
#
# Usage:
#   ./scripts/kube-tunnel.sh up        # start the tunnel (idempotent)
#   ./scripts/kube-tunnel.sh down      # stop it
#   ./scripts/kube-tunnel.sh status
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$REPO_ROOT/.secrets"
INSTANCE_ENV="$SECRETS_DIR/prod-instance.env"
SSH_USER="${SSH_USER:-ubuntu}"
SSH_KEY="${SSH_KEY:-}"
[ -n "$SSH_KEY" ] || { echo "SSH_KEY unset — set it to the path of the authorized private key"; exit 1; }
MATCH="ssh .* -L 6443:127.0.0.1:6443"

if [ -f "$INSTANCE_ENV" ]; then
  # shellcheck source=/dev/null
  . "$INSTANCE_ENV"
fi
IP="${PUBLIC_IP:?PUBLIC_IP missing — run bootstrap-prod.sh or bootstrap-existing.sh first, or set it in .secrets/prod-instance.env}"

case "${1:-status}" in
  up)
    if pgrep -f "$MATCH" >/dev/null 2>&1; then
      echo "tunnel already running"
    else
      ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -fN -L 6443:127.0.0.1:6443 "$SSH_USER@$IP"
      echo "tunnel started (127.0.0.1:6443 -> $SSH_USER@$IP)"
    fi
    ;;
  down)
    pkill -f "$MATCH" && echo "tunnel stopped" || echo "no tunnel running"
    ;;
  status)
    if pgrep -f "$MATCH" >/dev/null 2>&1; then
      echo "tunnel UP (127.0.0.1:6443 -> $SSH_USER@$IP)"
    else
      echo "tunnel DOWN"
    fi
    ;;
  *) echo "usage: kube-tunnel.sh [up|down|status]"; exit 2 ;;
esac
