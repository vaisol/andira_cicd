# Rollback / failure-scenario runbook

| # | Scenario | Detection | Action | Traffic impact |
|---|---|---|---|---|
| 1 | **Build/test failure** (typecheck, lint, unit, integration, migration idempotency, secret scan) | CI red | Fix and re-push; nothing was built or synced | none |
| 2 | **Trivy CI gate finds CRITICAL/HIGH** | build job fails before push | Remediate the vulnerability (base image/package update), re-run | none |
| 3 | **Migration failure on prod** (hook exit ≠ 0) | Argo CD sync fails at wave 1 | Diagnose from the hook Job logs; fix SQL; re-sync. Rollout untouched | Blue keeps 100% |
| 4 | **Green never becomes healthy** (image pull failure, crash loop, config error) | Rollout stuck Progressing; no cutover | Inspect preview pods; fix manifest/env; re-sync or abort (`kubectl argo rollouts abort oca-wl -n oca-wl`) | Blue keeps 100% |
| 5 | **Pre-promotion gate failure** (smoke / image-scan / release-policy) | AnalysisRun Failed; rollout aborted automatically | Fix root cause (endpoint regression, vuln, missing approval/policy version); re-sync | Blue keeps 100% (this is the automated pre-cutover rollback) |
| 6 | **Post-cutover regression** (bad behavior only visible under production traffic) | postPromotionAnalysis failure or on-call alert | `./scripts/rollback.sh` → `kubectl argo rollouts undo oca-wl -n oca-wl`; instant selector flip back to Blue (kept warm 5 min) | brief; < 1 request |
| 7 | **Data corruption discovered later** | customer report / audit | Rollback code (`undo` + revert bot PR) AND restore DB: `./scripts/rollback.sh --db-restore` (scale to 0 → pg restore → scale back) | planned outage during restore |
| 8 | **Instance loss** (OCI failure) | alerts down | `terraform apply` rebuilds; Argo CD re-syncs from git; restore Postgres from backup | full outage until restore |
| 9 | **Secret compromise** | secret-scan / audit | Rotate the secret (Sealed Secrets: re-seal + sync); if DB creds: rotate role passwords + re-seal; rotate OCI/Cloudflare tokens | none if done before abuse |

## Immediate rollback (the common case)

```bash
export KUBECONFIG=.secrets/kubeconfig-prod.yaml
./scripts/rollback.sh                      # instant Blue restore
./scripts/rollback.sh --full               # + git revert instructions for the bot PR
./scripts/rollback.sh --db-restore         # DB restore procedure
```

## Rules

- Never "roll forward" over a data-affecting migration in an emergency —
  restore the backup, then fix the migration forward-compatibly.
- Every rollback is logged in `CURRENT_TASKS_PLAN.md` (incident record),
  per repo policy.
- After an undo, the previous release's digest stays pinned in git until the
  next real release — do not leave the repo on the reverted digest without a
  follow-up fix.
