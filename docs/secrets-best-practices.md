# Secrets setup & maintenance — best practices

Secrets exist in three places; each has its own rules. No secret is ever in
git history (append-only — a committed secret is compromised; rotate).

## 1. GitHub (repo secrets + environment)

| Secret | Scope | Notes |
|---|---|---|
| `VITE_API_URL`, `VITE_BASE_DOMAIN`, `VITE_STRIPE_PUBLIC_KEY` | repo secrets | public-by-nature (client bundle), still treated as config |
| `TENANT_SLUGS`, `ADMIN_PASSWORD` | repo secrets | used by the PR matrix (migration job); rotate `ADMIN_PASSWORD` with each tenant admin change |
| `DEPLOY_TOKEN`, `PROD_IP` | **environment `production`** | release-sensitive: required reviewers gate every run; token = fine-grained PAT, only `contents:write` + `pull-requests:write` on `vaisol/andira_cicd`, **30-day expiry**, machine account preferred |
| Runner registration token | never stored | one-shot, GitHub Settings → Actions → Runners |

Rules:
- Least privilege: one PAT per purpose (deploy bot ≠ runner admin ≠ Argo repo-read).
- Expiry: all PATs ≤ 90 days, deploy token 30 days — renewal is a calendar task.
- Environment protection: `DEPLOY_TOKEN`/`PROD_IP` live in `production` env with
  required reviewers (setup: `scripts/setup-github-protection.sh`); reviewers
  = release approvers, minimum 1.
- Audit: review `Settings → Security → Secret scanning` alerts; the repo's
  `secret-scan.yml` + `check-no-secrets.sh` block key material in commits.

## 2. `.secrets/prod.env` (staging host, source of truth for sealing)

- Mode 600, inside gitignored `.secrets/`; never copy to other machines without
  `scp` + verification; delete when no longer needed.
- Generation: `openssl rand -hex 32` for SESSION_SECRET/JWT_SECRET/
  USER_JWT_SECRET/MASTER_ENCRYPTION_KEY; DB passwords random hex; reuse the
  staging values as a starting point but rotate after first seal.
- **Rotation procedure** (every 90 days or on suspicion):
  1. Update `.secrets/prod.env` with new values.
  2. `./scripts/kube-tunnel.sh up && ./scripts/seal-secrets.sh` (re-seal).
  3. Commit the sealed files → Argo CD syncs → restart the rollout
     (`kubectl -n oca-wl argo rollouts restart oca-wl`).
  4. Rotation side-effects to expect: SESSION/JWT rotation invalidates all
     active sessions (announce maintenance); `MASTER_ENCRYPTION_KEY`/`PQC_KEYS`
     rotate ONLY via the app's key-versioning (`server/rotate-kek.ts` pattern)
     — never blind-replace or ciphertext is unreadable.
  5. DB passwords: `ALTER ROLE oca_app PASSWORD '…'` + `ALTER ROLE ocadb …`
     (migrator), then re-seal both pairs.
- SMTP/PIX/Stripe keys: rotate at the provider, then update prod.env + re-seal.
- `CLOUDFLARED_TOKEN`: rotate in CF dashboard → update prod.env → re-seal; old
  token revoked immediately after.

## 3. Cluster secrets (Sealed Secrets)

- Encrypted in git (committable), decrypted ONLY by the prod cluster's
  controller key. The **controller key is itself a secret asset**:
  - Backup: `kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml` → keep in the
    operator vault (encrypted). Without it, all sealed files must be re-sealed.
  - Rotation (annual): `kubectl -n kube-system exec deploy/sealed-secrets-controller -- kubeseal --rotate`
    then re-seal everything with the new cert and commit.
- Never re-encrypt inside CI; sealing happens only on the staging host with
  the operator's key material present.
- Emergency (key lost): delete the controller secret (regenerates a new key),
  re-seal from `.secrets/prod.env`, sync.

## 4. Maintenance cadence (calendar)

| When | Action |
|---|---|
| Weekly | GitHub secret-scanning alerts triage; `docker logs andira-runner` sanity |
| Monthly | Check PAT expiry; prune old Zot digests (`crane`/zot GC job) |
| Quarterly | Rotate prod.env secrets + DB passwords; re-seal |
| Annual | Sealed Secrets key rotation; full restore drill |

## 5. Incident rules

- A secret in git history = compromised → rotate at the provider immediately,
  then scrub history (`git filter-repo`); never just delete the file.
- A leaked `DEPLOY_TOKEN` → revoke in GitHub → re-issue → update environment.
- A leaked prod SSH key → regenerate keypair, replace in the instance's SSH
  keys, re-run `bootstrap-existing.sh` connectivity checks.
