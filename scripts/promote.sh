#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# promote.sh — the human AUTHORIZATION step of the Blue-Green pipeline.
#
# Argo Rollouts prepares Green on the preview service and runs all gates
# (smoke, image scan, release policy) with autoPromotionEnabled: false.
# The rollout then PAUSES and waits. This script:
#   1. shows the gate results and the diff between Blue and Green
#   2. requires explicit confirmation (the authorization)
#   3. promotes — the active-service selector flips to Green
#
# Requires the SSH kube tunnel: ./scripts/kube-tunnel.sh up
#
# Usage: ./scripts/promote.sh [--yes]      # --yes skips the prompt
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KUBECONFIG_FILE="${KUBECONFIG:-$REPO_ROOT/.secrets/kubeconfig-prod.yaml}"
export KUBECONFIG="$KUBECONFIG_FILE"

NS=oca-wl
ROLLOUT=oca-wl
YES=false
[ "${1:-}" = "--yes" ] && YES=true

echo "═══ PRE-PROMOTION REVIEW ═══"
kubectl -n "$NS" argo rollouts get rollout "$ROLLOUT" || true

echo
echo "gate (AnalysisRun) results:"
kubectl -n "$NS" get analysisrun -l rollout="$ROLLOUT" --sort-by=.metadata.creationTimestamp \
  -o custom-columns=NAME:.metadata.name,PHASE:.status.phase,STARTED:.status.startedAt 2>/dev/null | tail -5 || true

echo
echo "preview pod images (Green):"
kubectl -n "$NS" get pods -l "app=oca-wl" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[*].image}{"\n"}{end}' 2>/dev/null || true

if [ "$YES" = false ]; then
  read -r -p "Authorize the Blue→Green cutover? (type YES): " answer
  [ "$answer" = "YES" ] || { echo "aborted — Blue keeps serving"; exit 1; }
fi

echo
echo "[promote] authorizing cutover…"
kubectl -n "$NS" argo rollouts promote "$ROLLOUT"
kubectl -n "$NS" argo rollouts status "$ROLLOUT" --timeout=5m || true
echo "[promote] DONE — verify: curl -s https://DOMAIN/api/status  (rollback: ./scripts/rollback.sh)"
