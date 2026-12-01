#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# bootstrap-prod.sh — provisions a NEW OCI prod instance (Terraform) and
# wires GitOps. For an ALREADY-EXISTING instance use bootstrap-existing.sh.
#
# Phases: preflight → terraform apply (instance + cluster bootstrap via
# user-data) → kubeconfig → Argo CD registration + root app.
#
# Env: GITHUB_TOKEN (fine-grained, contents:read on vaisol/andira_cicd)
#      TF_VAR_tenancy_ocid, TF_VAR_ssh_public_key, TF_VAR_staging_cidr,
#      TF_VAR_k3s_token (openssl rand -hex 24) unless set in terraform.tfvars
#
# NOTE: terraform apply creates cloud resources and the user-data script installs
# cluster services on the new instance — run only with the owner's approval.
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$REPO_ROOT/.secrets"
KUBECONFIG="$SECRETS_DIR/kubeconfig-prod.yaml"
TF_DIR="$REPO_ROOT/terraform"
PLAN_ONLY=false
SKIP_APPLY=false

usage() { cat <<'EOF'
Usage: bootstrap-prod.sh [--plan-only] [--skip-apply] [--ssh-key PATH] [--user NAME]
  --plan-only    stop after terraform plan
  --skip-apply   instance already provisioned; continue from kubeconfig
EOF
}

SSH_USER="${SSH_USER:-ubuntu}"
SSH_KEY="${SSH_KEY:-}"

for arg in "$@"; do
  case "$arg" in
    --plan-only) PLAN_ONLY=true ;;
    --skip-apply) SKIP_APPLY=true ;;
    --ssh-key) SSH_KEY="$2"; shift 2 ;;
    --user) SSH_USER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $arg"; usage; exit 2 ;;
  esac
done

[ -n "$SSH_KEY" ] || { echo "SSH_KEY unset — pass --ssh-key PATH or set SSH_KEY env (path to the authorized private key)"; exit 1; }
[ -f "$SSH_KEY" ] || { echo "ssh key not found: $SSH_KEY"; exit 1; }

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

# ── 1. preflight ───────────────────────────────────────────────────────
echo "[1/4] preflight"
for bin in kubectl ssh; do
  command -v "$bin" >/dev/null || { echo "missing: $bin"; exit 1; }
done
if [ "$SKIP_APPLY" = false ]; then
  TF_BIN=""
  for c in tofu terraform; do
    if command -v "$c" >/dev/null; then TF_BIN="$c"; break; fi
  done
  if [ -z "$TF_BIN" ]; then
    echo "terraform/opentofu not found — install with the user's approval (https://opentofu.org/docs/intro/install/)"
    exit 1
  fi
  for v in TF_VAR_tenancy_ocid TF_VAR_ssh_public_key TF_VAR_staging_cidr; do
    if [ -z "${!v:-}" ]; then
      echo "missing env: $v (or set tenancy_ocid/ssh_public_key/staging_cidr in terraform.tfvars)"
      exit 1
    fi
  done
  if [ -z "${TF_VAR_k3s_token:-}" ] && ! grep -q '^k3s_token' "$TF_DIR/terraform.tfvars" 2>/dev/null; then
    echo "missing k3s_token — generate: export TF_VAR_k3s_token=\$(openssl rand -hex 24)"
    exit 1
  fi
fi

# ── 2. terraform ───────────────────────────────────────────────────────
if [ "$SKIP_APPLY" = false ]; then
  echo "[2/4] terraform ($TF_BIN)"
  cd "$TF_DIR"
  "$TF_BIN" init
  "$TF_BIN" plan -out=/tmp/andira-prod.tfplan
  if [ "$PLAN_ONLY" = true ]; then echo "plan only — done"; exit 0; fi
  "$TF_BIN" apply /tmp/andira-prod.tfplan
  PUBLIC_IP=$("$TF_BIN" output -raw public_ip)
  cd "$REPO_ROOT"
else
  [ -f "$SECRETS_DIR/prod-instance.env" ] || { echo "missing .secrets/prod-instance.env (run once without --skip-apply)"; exit 1; }
  # shellcheck source=/dev/null
  . "$SECRETS_DIR/prod-instance.env"
fi
echo "PUBLIC_IP=$PUBLIC_IP" > "$SECRETS_DIR/prod-instance.env"
chmod 600 "$SECRETS_DIR/prod-instance.env"

# ── 3-4. shared post-bootstrap phases ──────────────────────────────────
# shellcheck source=lib/post-bootstrap.sh
export SSH_USER SSH_KEY
. "$REPO_ROOT/scripts/lib/post-bootstrap.sh"

wait_bootstrap_done "$PUBLIC_IP" "$SSH_USER"
fetch_kubeconfig "$PUBLIC_IP" "$SSH_USER" "$KUBECONFIG"
start_kube_tunnel "$PUBLIC_IP" "$SSH_USER"
register_argocd "$REPO_ROOT" "$KUBECONFIG"
print_next_steps "$PUBLIC_IP"
