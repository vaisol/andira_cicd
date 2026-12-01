#!/usr/bin/env bash
# ───────────────────────────────────────────────────────────────────────
# setup-github-protection.sh — one-shot GitHub configuration for the
# release path (uses the gh CLI; needs a PAT with repo admin scope).
#
# What it configures on the oca_wl repo:
#   1. Environment `production` + deployment branch policy so its secrets
#      (DEPLOY_TOKEN, PROD_IP) are ONLY usable by the production branch —
#      plan-independent hardening (works on GitHub Free).
#   2. Branch protection on `production` (PRO/Team plans only):
#        • PR required, 1 approving review, dismiss stale reviews
#        • required status checks: test-server, test-client,
#          migration-idempotency, secret-scan  (the pre-merge matrix)
#        • administrators can't bypass; force-push/deletion blocked
#      → on GitHub Free (private repo) the API returns 403; the script
#        reports it and continues. Enforcement fallback that works on
#        every plan: the workflow's build-and-release job has
#        `needs: [test-server, test-client, migration-idempotency,
#        secret-scan]`, so a release physically cannot run unless the
#        whole matrix is green — branch protection only adds the
#        merge-side gate (PR review), which stays a process control.
#
# Fallback (no gh): configure the same in the web UI:
#   Settings → Environments → production → Deployment branches → Selected
#     → add "production"
#   Settings → Branches → Add branch protection rule → production (Pro+)
# ───────────────────────────────────────────────────────────────────────
set -euo pipefail

OWNER="${OWNER:-vaisol}"
REPO="oca_wl"
command -v gh >/dev/null || { echo "gh CLI not installed"; exit 1; }
[ -n "${GH_TOKEN:-}" ] || { echo "GH_TOKEN unset (repo-admin PAT)"; exit 1; }
export GH_TOKEN

echo "[1/2] environment production + deployment branch policy"
gh api -X PUT "repos/$OWNER/$REPO/environments/production" --input - <<'JSON' --jq '.name'
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
gh api -X POST "repos/$OWNER/$REPO/environments/production/deployment-branch-policies" \
  -f name=production -f type=branch --jq '.name' >/dev/null \
  && echo "branch policy: environment secrets usable by production branch only"

echo "[2/2] branch protection on production (GitHub Pro/Team only)"
if gh api -X PUT "repos/$OWNER/$REPO/branches/production/protection" \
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
  --jq '.url' 2>/dev/null; then
  echo "protection set"
else
  cat <<'EOF'
branch protection SKIPPED: private repo on GitHub Free (needs Pro/Team).
Enforcement that IS active on this plan:
  • build-and-release job: needs the full matrix green (test-server,
    test-client, migration-idempotency, secret-scan) before it can run
  • environment production: branch policy restricts its secrets to the
    production branch only
  • process control: pushes to production are release events done by
    authorized operators only
EOF
fi

cat <<'EOF'
Done. Remaining manual steps in the GitHub UI:
  • Settings → Environments → production → Add secret: DEPLOY_TOKEN, PROD_IP
    (PROD_IP value comes in Phase B; reviewers rules are Pro/Team only)
  • Repo secrets (not environment): VITE_API_URL, VITE_BASE_DOMAIN,
    VITE_STRIPE_PUBLIC_KEY, TENANT_SLUGS, ADMIN_PASSWORD
EOF
