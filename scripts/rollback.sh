#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# rollback.sh — instant Blue→Green rollback (and the longer paths).
# Uses the Argo Rollouts rollback window: the previous (Blue) ReplicaSet is
# kept scaled up for scaleDownDelaySeconds after cutover, so `undo` flips
# the active-service selector back immediately — no image rebuild.
#
# Usage:
#   ./scripts/rollback.sh                # instant rollout undo (safe path)
#   ./scripts/rollback.sh --full         # undo + git revert instructions
#   ./scripts/rollback.sh --db-restore   # print the DB restore procedure
# Requires the SSH kube tunnel (scripts/kube-tunnel.sh up) — the kubeconfig
# points at https://127.0.0.1:6443.
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KUBECONFIG_FILE="${KUBECONFIG:-$REPO_ROOT/.secrets/kubeconfig-prod.yaml}"
export KUBECONFIG="$KUBECONFIG_FILE"

NS=oca-wl
ROLLOUT=oca-wl

undo() {
  echo "[rollback] inspecting rollout status…"
  kubectl -n "$NS" get rollout "$ROLLOUT"
  if kubectl -n "$NS" get secret "$ROLLOUT" >/dev/null 2>&1; then :; fi
  echo "[rollback] undoing to previous revision (active selector flips back to Blue)…"
  kubectl argo rollouts undo "$ROLLOUT" -n "$NS"
  kubectl argo rollouts status "$ROLLOUT" -n "$NS" --timeout=5m || true
  echo "[rollback] done — verify with:"
  echo "  curl -s https://DOMAIN/api/status"
  echo "  kubectl -n $NS argo rollouts get rollout $ROLLOUT"
}

git_revert_notes() {
  echo "[rollback:git] the bot PR for the bad release is in vaisol/andira_cicd:"
  echo "  gh pr list --repo vaisol/andira_cicd --state merged --limit 5"
  echo "  revert the digest change (git revert on main) — Argo CD re-syncs Blue."
}

db_restore_notes() {
  cat <<'EOF'
[rollback:db] Postgres restore procedure (backups: nightly CronJob, gpg-encrypted
to OCI Object Storage via pre-authenticated URL; see docs/deployment-guide.md):
  1. Locate the backup PAR + passphrase (prod vault), download the tarball.
  2. Scale the app to zero:  kubectl -n oca-wl rollout undo is NOT enough for data
     — pause traffic first: kubectl -n oca-wl scale rollout oca-wl --replicas=0
  3. Restore: kubectl -n oca-wl exec -it postgres-0 -- sh
       gpg --decrypt backup.gpg | gunzip | psql -U DB_USER -d DB_NAME
     (init-db.sql + seeders re-run idempotently on the next sync)
  4. Scale back: kubectl -n oca-wl scale rollout oca-wl --replicas=2
EOF
}

case "${1:-}" in
  --full) undo; git_revert_notes ;;
  --db-restore) db_restore_notes ;;
  "") undo ;;
  *) echo "unknown arg"; exit 2 ;;
esac
