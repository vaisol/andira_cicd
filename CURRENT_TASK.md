# CURRENT TASK — Andira DevSecOps: local setup + production Blue-Green deployment

> Living checklist. Reference for completing the rollout.
> Repos: `andira_cicd` (branch `feat/blue-green-cicd`) · `oca_wl` (branch `feat/ci-cd-workflow`)
> Full runbook: `docs/devsecops-setup-guide.md` · Secrets rules: `docs/secrets-best-practices.md`

## Phase A — DevSecOps environment on this host (staging)

- [x] CI/CD design + all artifacts committed in `andira_cicd` (terraform, gitops, policies, templates, scripts, docs)
- [x] `kubectl v1.37.2` + `kubeseal v0.41.2` installed on this host
- [x] Register the runner (NATIVE): `~/actions-runner` (moved out of oca_wl repo, gitignored there),
      labels `self-hosted,linux,andira`, name `andira-staging`, systemd service active, "Listening for Jobs"
- [x] `.secrets/prod.env` prepared from `.env.onprem` (34 keys; 11 pending — see Phase C)
- [x] oca_wl `feat/ci-cd-workflow`: production pipeline + `server/nixpacks.toml` + `Dockerfile.nginx`
- [x] Pipeline: PR matrix as required status checks; release job gated to `production` environment
- [x] Manual-authorization promotion (`autoPromotionEnabled: false`, `scripts/promote.sh`)
- [x] Self-hosted Zot registry on prod (no cloud registry; crane push over SSH tunnel)
- [x] Argo CD CORE mode (light prod: no UI/redis); SSH-tunnel-only cluster access
- [x] Docs: setup guide, secrets best practices, deployment guide, rollback runbook, readiness checklist, test-gap report
- [x] Install `gh` (2.106.0) + auth as vaisol (PAT, scopes read:org/repo)
- [x] Environment `production` created + **deployment branch policy** (secrets usable by
      `production` branch only — works on GitHub Free)
- [x] Branch protection on `production`: ATTEMPTED — **paywalled on GitHub Free** (private repo,
      needs Pro/Team). Active enforcement instead: release job `needs:` the full matrix
      (test-server/test-client/migration-idempotency/secret-scan) + PR review as process control
- [ ] GitHub secrets (user adds in UI — values ready):
      - [ ] environment `production`: `DEPLOY_TOKEN` (fine-grained PAT, 30d), `PROD_IP` (Phase B)
      - [ ] repo secrets: `VITE_API_URL` = https://onlinecertifiedagreement.com/api ·
            `VITE_BASE_DOMAIN` = onlinecertifiedagreement.com ·
            `TENANT_SLUGS` = andira,ptacelerasesi ·
            `ADMIN_PASSWORD` = prod value from `.secrets/prod.env` (must match sealed prod env) ·
            `VITE_STRIPE_PUBLIC_KEY` = **placeholder OK for now** (Stripe not in prod yet — see note)
- [x] Push `andira_cicd` (`681e13c`) + oca_wl (`1211d43`) feature branches to GitHub (verified via API)

## Phase B — production instance (light stack, Brazil)

- [x] Prod details: public IP + Ubuntu 24.04.5 LTS recorded in `.secrets/prod-instance.env`
      (gitignored — never in commits); **aarch64** (2 vCPU / 11 GiB / 191G free)
- [x] SSH key authorized on the instance + verified (sudo NOPASSWD OK, DNS OK) —
      key path lives only in the local ops runbook (gitignored)
- [x] Security list egress: TCP 443/80 (+53/123) verified working on the instance
- [x] Create `GITHUB_TOKEN` PAT (fine-grained, Contents read-only on andira_cicd) → stored as
      Argo CD repo credential `andira-repo-creds`
- [x] Bootstrap COMPLETE: k3s Ready, Argo CD core + Rollouts + Sealed Secrets running,
      `default` AppProject created, `root` app Synced/Healthy (auto-sync on main)
      (fixes along the way: bash-invoked tpl, registries.yaml dir, server-side apply for CRDs)
- [x] Merged `feat/blue-green-cicd` → `main` (c82de5d): addons app Synced (Zot arm64 Running,
      cloudflared waiting on sealed token), oca-wl app Progressing (kustomize `digest` field)
- [x] Verify cluster: `./scripts/kube-tunnel.sh up && kubectl get pods -A` (all Running)
- [x] Verify Argo CD: `kubectl -n argocd get application root` → Synced/Healthy

## Phase C — secrets + edge

- [x] `.secrets/prod.env`: DOMAIN_NAME + TIMEZONE (America/Sao_Paulo) set; ADMIN_PASSWORD rotated;
      SMTP_*/PIX_* stay empty (optional — staging runs without them too; fill when providers exist)
- [x] Cloudflare tunnel token sealed → `cloudflared-token` secret decrypted ✓ (token from user, 0600 file, deleted after seal)
- [x] `./scripts/seal-secrets.sh` → sealed-secret.yaml + sealed-token.yaml committed (`c8f7618`/`38f153a`)
- [x] Argo CD decrypts: oca-wl-secrets 32 keys ✓ → postgres Running ✓ → migration hook DONE
      (schema + andira/ptacelerasesi tenants + app role) → Rollout created (2 desired, placeholder digests
      → ImagePullBackOff until first release — expected)
- [x] Cloudflared → CF edge: **connected** (4 QUIC connections, São Paulo PoPs, 0 restarts).
      Fixed along the way: egress 7844 (security list), probe path `/readyz`→`/metrics`,
      metrics bound to `0.0.0.0:2000` (kubelet probes hit the pod IP, not loopback)
- [ ] Cloudflare dashboard: tunnel routes `(wildcard.)onlinecertifiedagreement.com → traefik…:80`,
      DNS swap staging→prod tunnel CNAME, SSL/TLS mode Full + Always Use HTTPS — user
- [ ] Zot reachability: `kubectl -n addons get pod -l app=zot` Running ✓ (done above)

## Phase D — first release (end-to-end proof)

- [x] Cut `production` branch in oca_wl from the SESI-simplified state (workflow + Dockerfile.nginx + nixpacks.toml shipped)
- [x] Push `production` → CI matrix green → Nixpacks builds → Trivy → crane push (SSH tunnel) → bot PR merges (direct merge; --auto GraphQL unreliable)
- [x] Argo CD first sync: Postgres up → migration hook (wave 1) → Rollout live
- [x] Prod LIVE: apex + wildcard 200 via Cloudflare, /api/status 200, /login 200 (release 9acd7c4 / d14a7c0)
- [ ] Gates + PAUSE: Blue→Green promotion path not yet exercised (both releases produced identical digests → no Green RS). Next real change exercises it.
- [ ] Authorize: `./scripts/promote.sh` (review gates, type YES) → cutover — pending a real change
- [x] Verify public path: `curl -s https://onlinecertifiedagreement.com/api/status` → 200
- [ ] Second release exercises the real Blue→Green swap + `./scripts/rollback.sh` drill

Fixed on the way (deployed): CRD rollouts args schema (top-level args; per-template args absent in v1.10.2 schema), smoke-tests split preview/active, argo-rollouts controller `latest`→v1.10.2 pin, configMapGenerator `options.disableNameSuffixHash` (kustomize v5), SkipHealthCheck on the Rollout (paused rollouts hang Argo syncs), Zot `compat: docker2s2` + read/write timeouts + commit/dedupe + Recreate (hostPort), prod.env DATABASE_URL/VITE_API_URL re-seal, workflow hardening (SHA-pinned actions, digest-pinned Trivy, crane checksums, tunnel trap-cleanup, permissions+concurrency, workflow_dispatch), nginx base apk-upgrade, cloudflared --token-file 0444, non-root migrate/analysis Jobs, postgres NetworkPolicy, scoped AppProject, kubeconfig 0600/kubeseal arch in bootstrap.

## Phase E — day-2 hardening + go-live

- [ ] Backup CronJob verified + one **restore drill** from the encrypted artifact
- [ ] Readiness checklist: `docs/production-readiness-checklist.md` (all boxes)
- [ ] DNS/Cloudflare cutover for TENANT hostnames (`andira.`/`ptacelerasesi.` still route to staging!) + staging cloudflared/nginx teardown — awaiting user (see below)
- [ ] Implement gap-analysis test suites (priority: backend G-2/G-5/G-6, then frontend) — `docs/test-coverage-and-gaps.md`
- [ ] Optional CI gates: bundle-size budget, coverage threshold, Playwright E2E smoke (staging)
- [ ] Optional upgrades (deliberately OFF for light prod): Argo CD web UI, Prometheus/Grafana, Harbor

## Blocked on / awaiting user (host/external changes need your approval)

| Item | Status |
|---|---|
| Tenant DNS cutover (CF dashboard) | **HELD** — partners are testing staging; `andira.`/`ptacelerasesi.` keep routing to the staging tunnel until they finish. Revisit after partner testing window closes. |
| Staging teardown | **HELD** (same reason) — do NOT disable staging cloudflared/nginx yet. Staging must remain fully functional for partners. |
| Runner host: remove `~/.ssh/id_oca_cicd` | **DEFERRED** — deployment does NOT need it (CI now uses the restricted `ci-deploy` key via the SSH_KEY secret). Keep as admin key; consider moving it off the runner host. |
| Runner host: sudoers restriction + systemd hardening | pending approval |
| SMTP/PIX values | Optional: fill SMTP_* / PIX_* in prod.env + re-seal (email/PIX features stay off until then). |

## Done (approved items 4 & 5, 2026-12-03)

- [x] **k3s upgraded v1.37.2 → v1.37.3+k3s1** on prod (Traefik 3.7.19/CoreDNS/containerd/Go 1.26.11 security bumps); tpl pin updated; node Ready, app 200 after.
- [x] **sshd hardening**: global `AllowTcpForwarding local` + `Match User ci-deploy { PermitOpen 127.0.0.1:5000, ForceCommand /bin/false }`; kube-API tunnel (6443) + admin shell unaffected.
- [x] **Dedicated CI deploy key** `ci-deploy` (ed25519, no shell, forward-only to 127.0.0.1:5000); SSH_KEY secret rotated to it; workflow now SSHes as `ci-deploy@`. Verified: release run 47137640500 green end-to-end with the restricted key.
- [x] **Zot auth enabled**: htpasswd (`$2b$` bcrypt, user `ci`, random password in prod.env), accessControl ci-only write + anonymous read (containerd mirror ignores URL creds; pulls stay anonymous), tcp probes, sealed secret `zot-auth`, `crane auth login` in CI, trivy gate authenticates, GitHub secrets ZOT_USER/ZOT_PASSWORD. Verified: anon 401 / ci 200, authenticated release push OK, pod re-pull OK.

## Decisions locked (context)

- **HARD RULE (owner directive): never commit/push key locations, key material, or ssh
  access instructions** — enforced by `scripts/check-no-secrets.sh` (pre-commit) in both repos;
  operational access details live ONLY in the gitignored `docs/superpowers/ops/` runbook;
  the workflow gets the prod key via the `SSH_KEY` environment secret at release time

- **Stripe is NOT in use on prod yet** — `VITE_STRIPE_PUBLIC_KEY=pk_onprem_unconfigured` is an
  acceptable placeholder for now. WHEN Stripe goes live: get the live public key from the
  Stripe dashboard → update `.env.onprem` + GitHub repo secret → also add Stripe webhook
  secret(s) to `.secrets/prod.env` + re-seal → rebuild the client bundle (baked at build time).

- Prod = existing OCI instance in **Brazil** (`sa-saopaulo-1`), **arm64** (discovered at SSH verify)
  → images build **arm64 natively** on the arm64 runner (binfmt emulation removed from the pipeline);
  staging stays in AU
- Registry = **self-hosted Zot** on prod (hostNetwork :5000, private-by-network, no credentials)
- Argo = **core mode** (light); promotion = **manual authorization** (`promote.sh`)
- Images = arm64 (prod + runner both aarch64 — no emulation)
- Access = SSH-only (key location kept out-of-band, local runbook only); kube API + registry
  push ride tunnels; no inbound ports beyond 22
- Tests = full matrix blocks release; 27 backend / 61 frontend / 20 E2E new cases scoped

## STATUS (2026-12-11) — CSP header + OCI email runbook — NOT deployed

- **CSP** added to `gitops/apps/oca-wl/nginx.conf` (server block + hashed-asset and
  `/clients/` locations, which reset inherited `add_header`):
  `default-src 'self'; script-src 'self' https://js.stripe.com; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self' https://api.stripe.com; font-src 'self'; frame-src 'self' https://js.stripe.com https://hooks.stripe.com; object-src 'none'; base-uri 'self'; frame-ancestors 'none'`
  Stripe-safe on purpose: the SPA meta CSP already allows Stripe.js/Elements and React
  inline styles; a stricter header would be intersected with it and break checkout.
- Verified with `nginx:1.28-alpine`: `nginx -t` OK; a throwaway container returned the
  header on `/`, `/assets/x.js`, `/clients/acme/logo.png`.
- **Deploy caveat:** the ConfigMap is mounted with `subPath`, so Argo sync alone does not
  update the running nginx. After push: `kubectl -n oca-wl rollout restart rollout/oca-wl`
  then `./scripts/promote.sh` (autoPromotion is false). Not done here.
- **OCI Email Delivery runbook** (`docs/oci-email-delivery.md`): SPF
  `v=spf1 include:rp.oracleemaildelivery.com ~all`, DMARC quarantine, OCI-generated DKIM
  CNAME, approved sender, SMTP creds, sealed-secret steps. Manual: MCP defaults to
  `ap-sydney-1` with no compartment; DKIM targets/passwords are account-generated.
- `scripts/prod-env.example` gained `EMAIL_DISTRIBUTION_ENABLED`.
- OCA parity (same CSP) done in the `oca_wl` worktree with a new
  `server/__tests__/nginx-csp.test.ts`; not pushed/merged.
- **Not pushed** (repo policy) — operator pushes `main` to trigger Argo.
