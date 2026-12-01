#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# setup-github-protection.sh — one-shot GitHub configuration for the
# release path (uses the gh CLI + GH_TOKEN; token needs repo admin scope).
#
# What it configures on the oca_wl repo:
#   1. Branch protection on `production`:
#        • PR required, 1 approving review, dismiss stale reviews
#        • required status checks: test-server, test-client,
#          migration-idempotency, secret-scan  (the pre-merge matrix)
#        • administrators can't bypass; force-push/deletion blocked
#   2. Environment `production` with DEPLOY_TOKEN + PROD_IP secrets and
#      required reviewers (set reviewers in GitHub UI after creation).
#
# Fallback (no gh): configure the same in the web UI:
#   Settings → Branches → Add branch protection rule → production
#   Settings → Environments → production → add secrets + reviewers
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

OWNER="${OWNER:-vaisol}"
REPO="oca_wl"
command -v gh >/dev/null || { echo "gh CLI not installed"; exit 1; }
[ -n "${GH_TOKEN:-}" ] || { echo "GH_TOKEN unset (repo-admin PAT)"; exit 1; }
export GH_TOKEN

echo "[1/2] branch protection on production"
gh api -X PUT "repos/$OWNER/$REPO/branches/production/protection" \
  -f required_status_checks[strict]=true \
  -f required_status_checks[checks][][context]=test-server \
  -f required_status_checks[checks][][context]=test-client \
  -f required_status_checks[checks][][context]=migration-idempotency \
  -f required_status_checks[checks][][context]=secret-scan \
  -f enforce_admins=true \
  -f required_pull_request_reviews[dismiss_stale_reviews]=true \
  -f required_pull_request_reviews[required_approving_review_count]=1 \
  -f restrictions=null \
  -f allow_force_pushes=false \
  -f allow_deletions=false \
  --jq '.url' && echo "protection set"

echo "[2/2] environment production (deployment secrets live here)"
gh api -X PUT "repos/$OWNER/$REPO/environments/production" \
  -f wait_timer=0 --jq '.name' && echo "environment created"

cat <<'EOF'
Done. Remaining manual steps in the GitHub UI:
  • Settings → Environments → production → Add secret: DEPLOY_TOKEN, PROD_IP
    → "Required reviewers": add the release approvers (gates every release run)
  • Repo secrets (not environment): VITE_API_URL, VITE_BASE_DOMAIN,
    VITE_STRIPE_PUBLIC_KEY, TENANT_SLUGS, ADMIN_PASSWORD
  • Settings → Actions → Runners: grab a registration token for scripts/setup-runner.sh
EOF
