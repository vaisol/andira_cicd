# andira_cicd — Blue-Green GitOps CD for the Andira platform (oca_wl)

End-to-end automated staging → production Blue-Green deployment system for the
AI-integrated oca_wl application, deployed on a dedicated OCI instance via
k3s + Argo CD + Argo Rollouts.

```
 oca_wl repo (GitHub)                 staging host (this box)               OCI prod instance (sa-saopaulo-1)
 ──────────────────────              ─────────────────────────            ──────────────────────────────────
 push to `production` ──►  GitHub Actions self-hosted runner:              k3s (single node)
                           • Nixpacks build (server image)                 ├─ Argo CD (v3.6.3)
                           • Vite build + nginx image (SPA)                ├─ Argo Rollouts (v1.10.2)
                           • Trivy gate, then crane push over SSH tunnel ──►├─ Zot (private registry, :5000)
                           • bot PR: digest bump + init-db.sql sync        ├─ Sealed Secrets (v0.41.2)
                                │            └─► Traefik ─► oca-wl-active ──► Rollout oca-wl
                                ▼                                          │      Blue ⇄ Green (BlueGreen strategy)
                        andira_cicd@main ──► Argo CD auto-sync (GitOps)    └─ Postgres 16 (StatefulSet)
                                              Sync-wave migrate Job → Green preview → gates →
                                              HUMAN AUTHORIZATION (promote.sh) → cutover → rollback-ready.
```

## Repo map

| Path | Purpose |
|---|---|
| `terraform/` | Provisions the OCI prod instance (VCN, security lists, Ubuntu 24.04 + user-data bootstrap script (remote-bootstrap.sh.tpl) installing k3s/Argo CD/Argo Rollouts/Sealed Secrets) |
| `gitops/bootstrap/` | Root Argo CD Application (applied once by `scripts/bootstrap-prod.sh`) |
| `gitops/apps-of-apps/` | Child Applications: `addons`, `oca-wl` |
| `gitops/addons/` | Zot (private registry) + cloudflared (Cloudflare Tunnel) manifests |
| `gitops/apps/oca-wl/` | The Blue-Green app: Rollout, services, ingress, Postgres, migration hook, analysis gates, sealed secrets |
| `policies/` | Sandboxing (bubblewrap/Chromium/Flatpak), LLM guardrails, egress allowlists + example profiles |
| `templates/` | CI workflow + Nixpacks/nginx build templates to install in the oca_wl repo |
| `scripts/` | `bootstrap-prod.sh` (new instance), `bootstrap-existing.sh` (existing instance), `kube-tunnel.sh`, `seal-secrets.sh`, `promote.sh` (authorization gate), `rollback.sh` |
| `docs/` | DevSecOps setup guide (step-by-step), deployment guide, rollback runbook, readiness checklist, test-coverage & gap analysis |

## Quick start

1. Read `docs/deployment-guide.md` (architecture, promotion flow, bootstrap).
2. Fill `terraform/terraform.tfvars` from `terraform.tfvars.example`.
3. `./scripts/bootstrap-prod.sh` — provisions the instance, installs the cluster
   and Argo CD, registers this repo, and triggers the first sync.
4. `./scripts/seal-secrets.sh` — encrypts prod secrets (from `.secrets/prod.env`)
   into `gitops/**/sealed-*.yaml` using the prod cluster's Sealed Secrets cert.
5. Install `templates/oca-wl-build-production.yml` in the oca_wl repo; first
   release to `production` populates the pinned image digests.
6. Verify with `docs/production-readiness-checklist.md` before cutover.

## Pinned versions

Argo CD `v3.6.3` · Argo Rollouts `v1.10.2` · Sealed Secrets `v0.41.2` ·
k3s `v1.37.2+k3s1` · Nixpacks `v1.41.0` · crane `v0.22.1` · Zot `v2.1.23` · cloudflared `2026.11.2` ·
Trivy `v0.76.2` · Postgres `16.15-alpine` · nginx-unprivileged `1.28-alpine`

> Security note: this repo never contains plaintext secrets. Production secrets
> are Sealed Secrets (encrypted by the prod cluster's controller key) and
> machine-local files are gitignored. See `policies/` for guardrail policies.
