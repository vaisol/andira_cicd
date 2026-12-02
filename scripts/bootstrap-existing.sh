#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# bootstrap-existing.sh — bootstrap an ALREADY-CREATED OCI instance as the
# Andira prod cluster (skip Terraform instance creation).
#
# Requirements on the instance:
#   • Ubuntu 22.04/24.04, SSH reachable from this host (port 22 only),
#     passwordless sudo for the SSH user
#   • security list egress: 443/80/53/123 (GitHub/apt/Cloudflare)
#   • dedicated node: no existing k3s/docker stack (k3s will bind the node)
#   • >= 2 vCPU / 8GB RAM / 60GB disk recommended
#
# Cluster access afterwards is SSH-tunnel only (scripts/kube-tunnel.sh) —
# the kube API (6443) never needs an inbound rule.
#
# Usage:
#   ./scripts/bootstrap-existing.sh --ip <PUBLIC_IP> \
#       [--ssh-key PATH] [--user ubuntu] [--token <k3s-token>]
#   GITHUB_TOKEN=… ./scripts/bootstrap-existing.sh --ip <IP>   (repo creds)
#
# NOTE: this installs cluster services on the target instance — run only
# with the owner's approval (system + security configuration change).
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$REPO_ROOT/.secrets"
KUBECONFIG="$SECRETS_DIR/kubeconfig-prod.yaml"
TPL="$REPO_ROOT/terraform/remote-bootstrap.sh.tpl"
SSH_USER="${SSH_USER:-ubuntu}"
SSH_KEY="${SSH_KEY:-}"
IP=""
TOKEN=""

usage() { cat <<'EOF'
Usage: bootstrap-existing.sh --ip <PUBLIC_IP> [--ssh-key PATH] [--user NAME] [--token HEX]
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ip) IP="$2"; shift 2 ;;
    --ssh-key) SSH_KEY="$2"; shift 2 ;;
    --user) SSH_USER="$2"; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $1"; usage; exit 2 ;;
  esac
done

[ -n "$IP" ] || { usage; exit 2; }
[ -n "$SSH_KEY" ] || { echo "SSH_KEY unset — pass --ssh-key PATH or set SSH_KEY env (path to the authorized private key)"; exit 1; }
[ -f "$SSH_KEY" ] || { echo "ssh key not found: $SSH_KEY"; exit 1; }
[ -f "$TPL" ] || { echo "missing $TPL"; exit 1; }
[ -z "$TOKEN" ] && TOKEN="$(openssl rand -hex 24)"
export SSH_USER SSH_KEY

echo "[existing] verifying SSH + sudo on $IP as $SSH_USER…"
ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 "$SSH_USER@$IP" "sudo -n true" || {
  echo "SSH/sudo check failed — adjust --ssh-key/--user or enable passwordless sudo"
  exit 1
}

echo "[existing] rendering bootstrap script (k3s token generated)"
sed "s/__K3S_TOKEN__/$TOKEN/" "$TPL" > /tmp/andira-bootstrap.sh
chmod 700 /tmp/andira-bootstrap.sh

echo "[existing] uploading + running remote bootstrap (installs k3s/Argo CD/…)…"
scp -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new /tmp/andira-bootstrap.sh "$SSH_USER@$IP:/tmp/andira-bootstrap.sh"
ssh -i "$SSH_KEY" -o StrictHostKeyChecking=accept-new "$SSH_USER@$IP" "sudo bash /tmp/andira-bootstrap.sh"
rm -f /tmp/andira-bootstrap.sh

# ── shared post-bootstrap phases ───────────────────────────────────────
# shellcheck source=lib/post-bootstrap.sh
. "$REPO_ROOT/scripts/lib/post-bootstrap.sh"

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
echo "PUBLIC_IP=$IP" > "$SECRETS_DIR/prod-instance.env"
chmod 600 "$SECRETS_DIR/prod-instance.env"

wait_bootstrap_done "$IP" "$SSH_USER"
fetch_kubeconfig "$IP" "$SSH_USER" "$KUBECONFIG"
start_kube_tunnel "$IP" "$SSH_USER"
register_argocd "$REPO_ROOT" "$KUBECONFIG"
print_next_steps "$IP"

echo "[existing] NOTE: instance was NOT created by Terraform. To manage its network/"
echo "           lifecycle with Terraform later, import it (see terraform/README.md)."
