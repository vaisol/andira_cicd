# ───────────────────────────────────────────────────────────────────────
# bootstrap-prod.sh — provisions the OCI prod instance and wires GitOps.
# Run from the staging host. Phases:
#   1. preflight    — verify terraform/tofu, kubectl, ssh
#   2. terraform    — init/plan/apply (instance + cluster bootstrap)
#   3. kubeconfig   — fetch /etc/rancher/k3s/k3s.yaml via SSH
#   4. argocd       — wait for Argo CD, register this repo, apply root app
# Env: GITHUB_TOKEN (repo read for Argo CD) required for phase 4.
# Requires user approval for: terraform install on this host, OCI policies
# for the instance principal.
# ───────────────────────────────────────────────────────────────────────
#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_DIR="$REPO_ROOT/.secrets"
KUBECONFIG="$SECRETS_DIR/kubeconfig-prod.yaml"
TF_DIR="$REPO_ROOT/terraform"
PLAN_ONLY=false
SKIP_APPLY=false

usage() { cat <<'EOF'
Usage: bootstrap-prod.sh [--plan-only] [--skip-apply]
  --plan-only    stop after terraform plan
  --skip-apply   instance already provisioned; continue from kubeconfig
Env: GITHUB_TOKEN (fine-grained, contents:read on vaisol/andira_cicd)
     TF_VAR_tenancy_ocid, TF_VAR_ssh_public_key, TF_VAR_staging_cidr,
     TF_VAR_k3s_token (openssl rand -hex 24) unless set in terraform.tfvars
EOF
}

for arg in "$@"; do
  case "$arg" in
    --plan-only) PLAN_ONLY=true ;;
    --skip-apply) SKIP_APPLY=true ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown arg: $arg"; usage; exit 2 ;;
  esac
done

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

# ── 1. preflight ───────────────────────────────────────────────────────
echo "[1/4] preflight"
for bin in kubectl ssh; do
  command -v "$bin" >/dev/null || { echo "missing: $bin"; exit 1; }
done
TF_BIN=""
for c in tofu terraform; do
  if command -v "$c" >/dev/null; then TF_BIN="$c"; break; fi
done
if [ "$SKIP_APPLY" = false ] && [ -z "$TF_BIN" ]; then
  echo "terraform/opentofu not found — install with the user's approval (apt: opentofu; https://opentofu.org/docs/intro/install/)"
  exit 1
fi
if [ "$SKIP_APPLY" = false ]; then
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
  echo "PUBLIC_IP=$PUBLIC_IP" > "$SECRETS_DIR/prod-instance.env"
  chmod 600 "$SECRETS_DIR/prod-instance.env"
  cd "$REPO_ROOT"
else
  [ -f "$SECRETS_DIR/prod-instance.env" ] || { echo "missing .secrets/prod-instance.env (run once without --skip-apply)"; exit 1; }
  # shellcheck source=/dev/null
  . "$SECRETS_DIR/prod-instance.env"
fi

# wait for ssh + bootstrap completion
echo "waiting for cloud-init bootstrap (up to 15 min)…"
for i in $(seq 1 90); do
  if ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 ubuntu@"$PUBLIC_IP" \
       'sudo test -f /root/argocd-initial-admin-password.txt' 2>/dev/null; then
    echo "bootstrap complete (attempt $i)"; break
  fi
  [ "$i" = "90" ] && { echo "bootstrap timed out — check /var/log/andira-bootstrap.log on the instance"; exit 1; }
  sleep 10
done

# ── 3. kubeconfig ──────────────────────────────────────────────────────
echo "[3/4] kubeconfig"
ssh ubuntu@"$PUBLIC_IP" "sudo sed 's/127.0.0.1/$PUBLIC_IP/' /etc/rancher/k3s/k3s.yaml" > "$KUBECONFIG"
chmod 600 "$KUBECONFIG"
export KUBECONFIG
kubectl get nodes

# ── 4. argocd ──────────────────────────────────────────────────────────
echo "[4/4] argocd registration + root app"
kubectl -n argocd rollout status deployment/argocd-server --timeout=120s
if [ -z "${GITHUB_TOKEN:-}" ]; then
  echo "GITHUB_TOKEN unset — create the Argo CD repo credential manually (see docs/deployment-guide.md) and apply:"
  echo "  kubectl apply -f gitops/bootstrap/root-app.yaml"
  exit 0
fi
kubectl -n argocd create secret generic andira-repo-creds \
  --from-literal=url=https://github.com/vaisol/andira_cicd \
  --from-literal=username=x-access-token \
  --from-literal=password="$GITHUB_TOKEN" \
  --from-literal=type=git \
  --dry-run=client -o yaml | kubectl -n argocd apply -f -
kubectl -n argocd label secret andira-repo-creds argocd.argoproj.io/secret-type=repository --overwrite
kubectl apply -f "$REPO_ROOT/gitops/bootstrap/root-app.yaml"
kubectl -n argocd get application root

cat <<EOF

✔ Bootstrap complete. Next steps:
  1. Argo CD UI password: ssh ubuntu@$PUBLIC_IP 'sudo cat /root/argocd-initial-admin-password.txt'
  2. ./scripts/seal-secrets.sh           (encrypt prod secrets)
  3. Cloudflare Tunnel: create a remote-managed tunnel with token -> .secrets/prod.env
     CLOUDFLARED_TOKEN, then re-run seal script; set CF ingress:
       *.DOMAIN -> http://traefik.kube-system.svc.cluster.local:80
  4. Install templates/oca-wl-build-production.yml in oca_wl + push `production`
     (first release populates the pinned digests)
  5. Complete docs/production-readiness-checklist.md before cutover
EOF
