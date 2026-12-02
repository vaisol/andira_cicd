# DevSecOps setup guide — step by step (light production node)

Design principle: **the prod instance runs only what must run there** (GitOps
agent, registry, edge, DB, app). All the heavy lifting — builds, emulation,
scanning, sealing, operations — happens on the staging host.

Where things live:

| Component | Staging host (AU) | Prod instance (BR) |
|---|---|---|
| GitHub Actions runner (builds) | ✅ container | — |
| Nixpacks / buildx / Trivy / crane | ✅ | — |
| kubectl / kubeseal / operators' CLI | ✅ | kubeseal also installed (fallback) |
| k3s + Traefik | — | ✅ |
| Argo CD (CORE — no UI/redis) | — | ✅ |
| Argo Rollouts + Sealed Secrets | — | ✅ |
| Zot registry (private, :5000) | — | ✅ |
| cloudflared tunnel | — | ✅ |
| Postgres + oca-wl (Blue/Green) | — | ✅ |

Prod memory budget (typical): k3s system ≈ 0.5 GB · Traefik ≈ 0.1 · Argo CD
core ≈ 0.3 · Rollouts ≈ 0.06 · Sealed Secrets ≈ 0.03 · Zot ≈ 0.05 ·
cloudflared ≈ 0.03 · Postgres ≈ 0.5 · app Blue+Green (2×2 pods) ≈ 2.5 →
**≈ 4 GB steady, ~6 GB during cutover window** → 2 OCPU / 8 GB minimum,
**16 GB comfortable**.

---

## Phase A — staging host (DevSecOps environment)

A1. Tools (done on this host): `kubectl v1.37.2`, `kubeseal v0.41.2` in
    `/usr/local/bin`; docker + buildx present; an SSH keypair exists whose
    public half is authorized on prod (path kept in the local ops runbook).
A2. Secrets file: `.secrets/prod.env` prepared from `.env.onprem` (34 keys);
    fill the remaining ones later (PQC_KEYS, SMTP_*, PIX_KEY, PIX_TXID_PREFIX,
    PAYMENT_FALLBACK_PROVIDER, TIMEZONE, CLOUDFLARED_TOKEN).
A3. oca_wl repo: branch `feat/ci-cd-workflow` already carries the pipeline
    (`oca-wl-build-production.yml`), `server/nixpacks.toml`, `Dockerfile.nginx`
    (local commit, not pushed).
A4. GitHub runner — NATIVE (chosen path, registered by the owner):

    ```bash
    # in the runner bundle dir, after download from GitHub:
    ./config.sh --url https://github.com/vaisol/oca_wl --token <TOKEN> \
        --labels self-hosted,linux,andira --name andira-staging
    sudo ./svc.sh install && sudo ./svc.sh start   # systemd service, survives reboots
    ```
    The labels MUST match the pipeline's `runs-on: [self-hosted, linux, andira]`.
    Containerized alternative: `RUNNER_TOKEN=<token> ./scripts/setup-runner.sh`.
A5. GitHub configuration — one-shot script (needs `gh` + repo-admin token):

    ```bash
    GH_TOKEN=<repo-admin PAT> ./scripts/setup-github-protection.sh
    ```
    It creates the `production` environment with a **deployment branch
    policy** (its secrets are usable by the `production` branch only) and
    attempts `production` branch protection. NOTE: branch protection is a
    Pro/Team feature for private repos — on GitHub Free it is skipped, and
    enforcement comes from the workflow itself (`build-and-release` needs
    the full matrix green) plus PR review as a process control.
    Then in the UI: add `DEPLOY_TOKEN` + `PROD_IP` + `SSH_KEY` to the
    **environment** and `VITE_*`, `TENANT_SLUGS`, `ADMIN_PASSWORD` as
    **repo secrets**. Full rules + rotation cadence:
    `docs/secrets-best-practices.md`.

## Phase B — prod instance (light stack)

B1. Instance prerequisites (done out-of-band, see local ops runbook): SSH
    access from this host, passwordless sudo, security list egress
    443/80/53/123 and ingress SSH 22 only.
B2. Run the bootstrap (installs k3s + Argo CD CORE + Rollouts + Sealed
    Secrets + the registries.yaml Zot mirror; ~10 min):

    ```bash
    GITHUB_TOKEN=<contents:read PAT on vaisol/andira_cicd> \
      SSH_KEY=<path to the authorized private key> \
      ./scripts/bootstrap-existing.sh --ip <PROD_PUBLIC_IP>
    ```
B3. Verify: `./scripts/kube-tunnel.sh up && kubectl get pods -A` — argocd
    (2 workloads), argo-rollouts, kube-system/sealed-secrets all Running.
    `kubectl -n argocd get application root` → eventually Synced.

## Phase C — secrets + edge

C1. Fill `.secrets/prod.env` remaining keys; set `CLOUDFLARED_TOKEN`.
C2. `./scripts/seal-secrets.sh` → commits `gitops/**/sealed-*.yaml` (commit
    them in andira_cicd) → Argo CD syncs them to the cluster.
C3. Cloudflare dashboard: create remote-managed tunnel, set ingress
    `*.DOMAIN → http://traefik.kube-system.svc.cluster.local:80`;
    the tunnel token goes to CLOUDFLARED_TOKEN (sealed).
C4. PROD_DOMAIN in the 3 documented places (terraform.tfvars, ingress.yaml,
    release-metadata.yaml hostname) + `DOMAIN_NAME` in prod.env.

## Phase D — first release (end-to-end proof)

D1. Push oca_wl `feat/ci-cd-workflow` (your approval) and cut `production`
    from the SESI-simplified state.
D2. Push `production` → GitHub Actions: test matrix → Nixpacks builds →
    Trivy → crane push through the SSH tunnel into prod Zot → bot PR to
    andira_cicd with pinned digests → auto-merge.
D3. Argo CD syncs: Postgres up → migrations (wave 1) → Rollout creates Green
    on the preview service → gates run (smoke / image scan / release policy).
D4. **Authorization**: rollout pauses → `./scripts/promote.sh` (review gates,
    type YES) → cutover. First release has no previous Blue; the second
    release onward exercises the real Blue→Green swap.

## Phase E — day-2 operations

- Release: merge to `production` → wait for the paused rollout →
  `./scripts/promote.sh`.
- Rollback: `./scripts/rollback.sh` (instant) / `--db-restore` (data).
- Backups: nightly pg_dump → gzip → gpg → OCI Object Storage (PAR secret);
  run one restore drill before go-live.
- Verify with `docs/production-readiness-checklist.md`.

Optional heavier upgrades (deliberately OFF for light prod): Argo CD web UI
(swap `core-install.yaml` → `install.yaml`), Prometheus/Grafana stack,
Harbor instead of Zot.
