#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# seal-secrets.sh — encrypts production secrets against the prod cluster's
# Sealed Secrets cert and writes the git-committable SealedSecret files.
#
# Input:  .secrets/prod.env  (KEY=VALUE, gitignored — see scripts/prod-env.example)
# Output: gitops/apps/oca-wl/sealed-secret.yaml
#         gitops/addons/sealed-token.yaml
#
# Requires: kubeseal >= 0.41 (installed on the prod instance by the bootstrap
#           script; copy it to this host or install with the user's approval)
#           the SSH kube tunnel (scripts/kube-tunnel.sh up) — the kubeconfig
#           points at https://127.0.0.1:6443
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$REPO_ROOT/.secrets/prod.env"
KUBECONFIG_FILE="${KUBECONFIG:-$REPO_ROOT/.secrets/kubeconfig-prod.yaml}"
KUBESEAL_NS="kube-system"
KUBESEAL_NAME="sealed-secrets-controller"

command -v kubeseal >/dev/null || { echo "kubeseal not found (see header)"; exit 1; }
command -v kubectl >/dev/null || { echo "kubectl not found"; exit 1; }
[ -f "$ENV_FILE" ] || { echo "missing $ENV_FILE — copy scripts/prod-env.example and fill it"; exit 1; }
export KUBECONFIG="$KUBECONFIG_FILE"
kubectl cluster-info >/dev/null

# ── fetch the controller cert once (fresh every run) ──────────────────
CERT="/tmp/andira-sealed-cert-$$.pem"
trap 'rm -f "$CERT"' EXIT
kubeseal --controller-namespace "$KUBESEAL_NS" --controller-name "$KUBESEAL_NAME" --fetch-cert > "$CERT"

echo "[seal] sealing oca-wl-secrets + oca-wl-registry-pull"
{
  kubectl -n oca-wl create secret generic oca-wl-secrets --dry-run=client -o yaml \
    --from-env-file="$ENV_FILE" \
    | kubeseal --cert "$CERT" --controller-namespace "$KUBESEAL_NS" --controller-name "$KUBESEAL_NAME" --format yaml

  echo "---"

  kubectl -n oca-wl create secret docker-registry oca-wl-registry-pull --dry-run=client -o yaml \
    --docker-server="ap-sydney-1.ocir.io" \
    --docker-username="${OCIR_USERNAME:?set OCIR_USERNAME in the environment}" \
    --docker-password="${OCIR_AUTH_TOKEN:?set OCIR_AUTH_TOKEN in the environment}" \
    | kubeseal --cert "$CERT" --controller-namespace "$KUBESEAL_NS" --controller-name "$KUBESEAL_NAME" --format yaml
} > "$REPO_ROOT/gitops/apps/oca-wl/sealed-secret.yaml"
echo "[seal] wrote gitops/apps/oca-wl/sealed-secret.yaml"

# ── cloudflared tunnel token ───────────────────────────────────────────
TOKEN="$(grep -E '^CLOUDFLARED_TOKEN=' "$ENV_FILE" | cut -d= -f2- || true)"
if [ -n "$TOKEN" ]; then
  {
    kubectl -n addons create secret generic cloudflared-token --dry-run=client -o yaml \
      --from-literal=token="$TOKEN" \
      | kubeseal --cert "$CERT" --controller-namespace "$KUBESEAL_NS" --controller-name "$KUBESEAL_NAME" --format yaml
  } > "$REPO_ROOT/gitops/addons/sealed-token.yaml"
  echo "[seal] wrote gitops/addons/sealed-token.yaml"
else
  echo "[seal] CLOUDFLARED_TOKEN not set — skipping tunnel secret (add it and re-run)"
fi

echo "[seal] done — commit the sealed files; Argo CD syncs them to the cluster"
