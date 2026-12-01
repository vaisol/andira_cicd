# Andira Blue-Green Deployment Guide

## 1. Architecture overview

```
 GitHub                                          STAGING HOST (this box)                    OCI PROD INSTANCE (ap-sydney-1)
 ────────                                        ───────────────────────                    ────────────────────────────
 oca_wl repo:                                   GitHub Actions self-hosted                  k3s v1.37.2 (single node)
   main            → staging (deploy-onprem.sh)  runner [self-hosted, linux, andira]         ├─ Traefik (built-in)
   production      → release pipeline            • test matrix (server+client+integration    ├─ Argo CD v3.6.3 core (watches andira_cicd@main)
   (SESI-simplified                              • Nixpacks build server image               ├─ Argo Rollouts v1.10.2
    on-prem state)                               • Vite build → nginx image                  ├─ Sealed Secrets v0.41.2
                                                 • Trivy CRITICAL/HIGH gate                  ├─ cloudflared (outbound tunnel)
 andira_cicd repo (this one):                    • push prod Zot (SSH tunnel) + bot PR → andira_cicd          └─ oca-wl ns:
   main = GitOps truth  ─────────────────────────────────────────────────────────────────────►     Postgres StatefulSet
   (terraform/, gitops/,                                                        ▲ sync        Rollout oca-wl (Blue⇄Green)
    policies/, scripts/)                                          Argo CD ───────┘        active/preview Services + gates
```

**Key decisions**
- Production code = the SESI-simplified on-prem state (`production` branch of
  oca_wl, currently cut from `sesi-odonto-attachment-fake`); staging on this
  host keeps `deploy-onprem.sh` + docker-compose as-is.
- Images: Nixpacks deterministic builds → private in-cluster Zot registry
  (`zot.addons.svc.cluster.local:5000/andira/*`) on the prod node; CI pushes
  over an SSH tunnel (crane), kubelet pulls via the registries.yaml mirror —
  no registry port is ever exposed, no cloud registry costs.
- Promotion: Argo Rollouts BlueGreen — Green is exposed on a preview Service,
  gated by prePromotionAnalysis (smoke + Trivy + release policy), then the
  active-Service selector flips. Blue stays scaled for 5 min → instant rollback.
- Secrets: Sealed Secrets (encrypted in git, decrypted on the prod cluster only).
- Edge: Cloudflare Tunnel (outbound-only) → Traefik → active Service. No
  inbound ports except SSH 22 + kube API 6443 from the staging CIDR.
- DB: single Postgres StatefulSet shared by Blue and Green; migrations are an
  Argo CD Sync-wave hook and MUST be backward compatible (expand/contract).

## 2. End-to-end release/promotion flow

1. Dev merges to `production` in oca_wl (branch protection: required review —
   the human release approval; recorded by the bot as `release_approved: "true"`).
2. GitHub Actions runs the full gate matrix:
   - `test-server`: typecheck + unit + **all 3 DB integration files** against
     a Postgres service
   - `test-client`: typecheck + **lint (enforced)** + vitest + production build
   - `migration-idempotency`: `init-db.sql` + seed + app-role scripts applied
     **twice** against a scratch Postgres
   - `secret-scan`: `check-no-secrets.sh`
3. `build-and-release` (self-hosted runner):
   - Nixpacks build of `server/` → OCI tarball (amd64)
   - `npm run build` of `client/` → `oca-nginx` OCI tarball (amd64)
   - Trivy CRITICAL/HIGH gate on both tarballs (release blocks on findings)
   - crane pushes both to prod Zot over the SSH tunnel; digests captured
   - bot PR to `andira_cicd@main`: updates `kustomization.yaml` digests,
     `release-metadata.yaml` (sha/image/approval/policy versions) and syncs
     `gitops/apps/oca-wl/sql/*`; auto-merges (squash).
4. Argo CD auto-syncs `oca-wl` app:
   - wave 0: Postgres, PVCs, secrets (Sealed Secrets decrypt), services,
     analysis templates
   - wave 1: **migration hook** (init-db → seed → app-role; idempotent)
   - wave 2: Rollout — new Green ReplicaSet created on `oca-wl-preview`
   - Argo Rollouts runs prePromotionAnalysis against Green:
     smoke-tests → image-scan (Trivy) → release-policy (approval + min policy
     versions). **Any failure aborts the rollout; Blue keeps 100% traffic.**
5. **Authorization gate**: with `autoPromotionEnabled: false`, Argo Rollouts
   PAUSES after the gates pass and waits for a human: `./scripts/promote.sh`
   (shows gate results + Blue/Green diff, requires typing YES) runs
   `kubectl argo rollouts promote oca-wl` → active-Service selector flips →
   cutover; postPromotionAnalysis smoke re-checks the live path.
6. Rollback: `scripts/rollback.sh` (`kubectl argo rollouts undo oca-wl`) —
   instant flip back to the previous ReplicaSet while it is still warm.

## 3. Bootstrap (new prod instance)

1. Prereqs on staging host: terraform/opentofu, kubectl, ssh, kubeseal
   (installs require the user's approval on this host).
2. OCI auth: this host uses instance principal (`oci_auth = "InstancePrincipal"`);
   the instance's dynamic group needs compute-manage policies in the target
   compartment. Otherwise create an API key and set `oci_auth = "APIKey"`.
3. `cp terraform/terraform.tfvars.example terraform/terraform.tfvars` — set
   tenancy, SSH key, `staging_cidr` (this host's public IP /32), `k3s_token`,
   `domain_name`.
4. `GITHUB_TOKEN=… ./scripts/bootstrap-existing.sh --ip <PUBLIC_IP>`:
   renders `remote-bootstrap.sh.tpl`, runs it over SSH (k3s + Argo CD CORE +
   Argo Rollouts + Sealed Secrets — no UI server/redis on the prod node),
   then fetches kubeconfig, opens the SSH tunnel and applies the root
   Application.
5. `./scripts/seal-secrets.sh` — fills `.secrets/prod.env`
   (template: `scripts/prod-env.example`) → writes `sealed-secret.yaml` +
   `sealed-token.yaml`; commit them.
6. Cloudflare: create a remote-managed tunnel, put the run-token in
   `CLOUDFLARED_TOKEN`, set tunnel ingress `*.DOMAIN → http://traefik.kube-system.svc.cluster.local:80`.
7. Install in oca_wl: `server/nixpacks.toml`, `Dockerfile.nginx`,
   `.github/workflows/oca-wl-build-production.yml` (from `templates/`),
   register the self-hosted runner with labels `[self-hosted, linux, andira]`.
8. First push to `production` populates the pinned digests; Argo CD rolls out
   the initial revision.

### Bootstrap on an ALREADY-EXISTING instance

If the prod instance was created outside Terraform (console/CLI), use
`scripts/bootstrap-existing.sh` instead of steps 3–4 above:

```bash
GITHUB_TOKEN=… SSH_KEY=<key path> ./scripts/bootstrap-existing.sh --ip <PUBLIC_IP> --user ubuntu
```

Requirements on that instance: Ubuntu 22.04/24.04, passwordless sudo for the
SSH user, egress 443/80/53/123, no pre-existing k3s/docker stack, ≥ 2 vCPU /
8 GB. The script renders `terraform/remote-bootstrap.sh.tpl` (same single
source of truth as the Terraform user-data path), uploads and runs it over
SSH, then continues with the shared kubeconfig + Argo CD registration phases.
It records the IP in `.secrets/prod-instance.env` and fetches
`.secrets/kubeconfig-prod.yaml` — the same artifacts the Terraform path
produces. Running it installs cluster services on that instance (owner
approval required). To bring the instance under Terraform later:
`terraform import oci_core_instance.andira_prod <ocid>` (see
`terraform/README.md`).

**PROD_DOMAIN edit points (3):** `terraform/terraform.tfvars → domain_name`,
`gitops/apps/oca-wl/release-metadata.yaml → hostname`,
`gitops/apps/oca-wl/ingress.yaml → hosts` (and `DOMAIN_NAME` in
`.secrets/prod.env`).

## 7. Manual access configuration — GitHub ↔ prod instance

Everything that needs a manual, one-time wiring:

| Piece | Where | What to configure |
|---|---|---|
| **SSH keys (this host → prod)** | prod instance | The staging host's public key must be authorized on the instance and the private key path passed as `SSH_KEY` when running `bootstrap-existing.sh`/`kube-tunnel.sh`. Operational details (console steps, key location) live ONLY in the local, gitignored ops runbook. The kube API needs NO inbound rule. |
| **GitHub hook → CI trigger** | oca_wl repo | No webhook to configure — GitHub Actions sees the `push` event natively. The workflow (`templates/oca-wl-build-production.yml`) triggers on `push: branches: [production]`; push to `production` = release request. |
| **Self-hosted runner** | staging host + oca_wl repo | Register the Actions runner (Settings → Actions → Runners → New self-hosted runner) with labels `[self-hosted, linux, andira]`; it runs the Nixpacks/nginx builds, the crane push and the bot-PR step. Requires: docker + buildx + `gh` CLI and egress to GitHub. The prod SSH key is delivered as the `SSH_KEY` environment secret at release time — never mounted or copied on the runner. |
| **Deploy token (bot PR)** | oca_wl repo secrets | `DEPLOY_TOKEN`: fine-grained PAT with `contents:write` + `pull-requests:write` on `vaisol/andira_cicd` — the release pipeline opens the digest-pin PR and auto-merges it. |
| **Prod Zot push route (CI)** | oca_wl repo secrets | `PROD_IP` = the prod instance's public IP — the workflow opens an SSH tunnel to the node's Zot (port 5000 stays closed to the world; only SSH 22 is reachable). |
| **Argo CD → GitHub read** | prod cluster | `GITHUB_TOKEN` env when running the bootstrap — stored as a repo-credential Secret in the argocd namespace (`contents:read` on andira_cicd). |
| **VITE_* build-time vars** | oca_wl repo secrets | `VITE_API_URL` (https://PROD_DOMAIN), `VITE_BASE_DOMAIN`, `VITE_STRIPE_PUBLIC_KEY` — baked into the SPA at build time. |
| **Cloudflare Tunnel** | CF dashboard + `.secrets/prod.env` | Remote-managed tunnel token → `CLOUDFLARED_TOKEN` (sealed); ingress `*.DOMAIN → http://traefik.kube-system.svc.cluster.local:80`. |

## 8. DevSecOps flow — where humans and machines act

1. **Dev**: commits to a feature branch on oca_wl; PR into `production` with
   required review (branch protection) — the PR review is approval #1.
2. **CI (machine)**: on merge, the full test matrix runs — server typecheck +
   unit + 3 DB-integration files, client lint + typecheck + vitest + build,
   2× migration idempotency, secret scan. Any red = release blocked, nothing
   built.
3. **Build (machine)**: Nixpacks amd64 builds → Trivy gate → crane push to prod
   Zot over SSH → digests → bot PR to andira_cicd (approval #1 is stamped as
   `release_approved: "true"`).
4. **GitOps (machine)**: Argo CD syncs prod — migrations run (wave 1), Green
   starts on the preview service only.
5. **Gates (machine)**: prePromotionAnalysis — smoke, image scan, release
   policy. Failure = automatic abort, Blue untouched.
6. **Authorization (human)**: rollout PAUSES; operator reviews
   (`./scripts/promote.sh` shows gates + Blue/Green diff) and authorizes the
   cutover — approval #2, the Argo "ask".
7. **Verify (machine)**: postPromotionAnalysis smoke; Blue warm 5 min for
   instant `rollback.sh`.

## 4. Verification gates (summary)

| Gate | Where | Blocks |
|---|---|---|
| Typecheck + lint | CI jobs | release build |
| Unit suites (server 2145 / client 849) | CI jobs | release build |
| DB integration (tenant search_path, PIX race, share-token isolation) | CI job, real PG | release build |
| Migration idempotency (2× apply) | CI job, real PG | release build |
| Secret scan | CI job | release build |
| Trivy CRITICAL/HIGH (CI-side) | build job | image push |
| Migration hook (prod, idempotent) | Argo CD sync wave 1 | Rollout update |
| Smoke tests (live/health/status/private-path 404) | prePromotionAnalysis | cutover |
| Trivy image scan (cluster-side) | prePromotionAnalysis | cutover |
| Release policy (approval + min policy versions) | prePromotionAnalysis | cutover |
| Post-cutover smoke | postPromotionAnalysis | marks rollout Degraded → rollback |

## 5. Backups & restore

- Postgres backups: nightly CronJob → `pg_dump | gzip | gpg` → OCI Object
  Storage via pre-authenticated URL (secret). 7-day lifecycle rule.
- Restore procedure: `scripts/rollback.sh --db-restore`.
- Everything else (code, config, policies) is in git; the instance is
  disposable and rebuilt by Terraform + Argo CD.

## 6. Version pinning

See README "Pinned versions". Upgrades flow through the normal pipeline:
bump the pinned manifest/URL → PR → Blue-Green promotion.
