# Production readiness checklist — Andira Blue-Green cutover

## Infra (OCI / Terraform)

- [ ] `terraform plan` clean; instance `andira-prod` RUNNING in ap-sydney-1
- [ ] Security list verified: SSH 22 + kube API 6443 ONLY from `staging_cidr`;
      egress = 443/80/53/123/ICMP (no broad inbound)
- [ ] SSH key rotates with operator changes; no shared password auth
- [ ] Boot volume backup policy enabled (OCI)

## Cluster / GitOps

- [ ] k3s v1.37.2 node Ready; `kubectl get nodes` clean
- [ ] Argo CD v3.6.3 CORE mode healthy (argocd-repo-server +
      argocd-application-controller); UI intentionally absent — operators use
      kubectl/argocd CLI through the SSH tunnel
- [ ] Root Application synced; `addons` + `oca-wl` Applications Healthy
- [ ] Argo Rollouts controller + Sealed Secrets controller healthy
- [ ] Repo credential secret scoped to `contents:read` on andira_cicd

## Secrets

- [ ] `seal-secrets.sh` run; `sealed-secret.yaml` + `sealed-token.yaml` committed
- [ ] All boot-critical keys present (SESSION_SECRET, JWT_SECRET,
      USER_JWT_SECRET, MASTER_ENCRYPTION_KEY/PQC_KEYS, DB creds) — boot fails
      closed without them
- [ ] `DOMAIN_NAME`/`hostname`/ingress hosts all set to the same PROD_DOMAIN
      (the 3 documented edit points + prod.env)
- [ ] `.secrets/`, `*.tfvars`, kubeconfig never committed (gitignore verified)
- [ ] Zot registry healthy (`kubectl -n addons get pod -l app=zot`) and reachable in-cluster (`kubectl -n addons exec deploy/zot -- wget -qO- http://localhost:5000/v2/`)

## Edge / network

- [ ] Cloudflare Tunnel RUNNING (`cloudflared` readyz); remote ingress
      `*.DOMAIN → traefik.kube-system` verified for a test hostname
- [ ] curl `https://DOMAIN/api/status` → 200 with tenant Host header
- [ ] `/clients/*` private paths return 404 from the edge (smoke gate covers)
- [ ] DNS records + Cloudflare proxy/origin settings reviewed

## Data

- [ ] Postgres StatefulSet healthy; migrator (`DB_USER`) vs app role
      (`APP_DB_USER`, DML-only) separation verified
- [ ] Migration hook ran clean on a re-sync (idempotency exercised)
- [ ] Backup CronJob executed at least once; **restore drill done** from the
      encrypted artifact
- [ ] PVCs `postgres-data` + `oca-wl-data` present; Prune=false annotation in
      place for `oca-wl-data`

## Pipeline / tests

- [ ] Production workflow installed in oca_wl; `production` branch protected
      with required review
- [ ] Self-hosted runner registered with labels `[self-hosted, linux, andira]`
- [ ] Full CI matrix green on a production-branch push: server typecheck +
      unit + 3 DB integration files, client lint + typecheck + vitest + build,
      migration idempotency, secret scan
- [ ] New-gap test suites implemented (see `docs/test-coverage-and-gaps.md`):
      backend +27 cases, frontend +61, E2E +20, activated integration +8
- [ ] Trivy CI gate + cluster promotion gate both exercised (introduce a test
      CRITICAL image once in staging)
- [ ] Bot PR → Argo CD sync → Blue-Green promotion drill done end-to-end once:
      gates pass → rollout PAUSES → `scripts/promote.sh` authorizes cutover
      (verify analysis logs + the human confirmation step)

## Guardrails / policies

- [ ] `guardrail_policy_version` + `sandbox_profile_version` stamped ≥ minimums
- [ ] Egress allowlist entries reviewed for the app endpoints (OAuth, ViaCEP,
      Stripe, hCaptcha, PIX, SMTP)
- [ ] bwrap/Chromium wrappers deployed where tool execution exists; no
      `--no-sandbox` anywhere in prod (`grep` the repo + cluster)
- [ ] Policy docs reviewed by the owner; versions bumped on change

## Observability & ops

- [ ] Argo CD + Rollouts dashboards reachable by the operator
- [ ] `/metrics` scraped (or at least reachable in-pod) and alerting wired
      for: rollout Degraded, AnalysisRun Failed, Postgres down, backup failure
- [ ] Rollback runbook drilled: `rollback.sh` undo verified once
- [ ] Incident logging location (CURRENT_TASKS_PLAN.md) agreed

## Cutover sign-off

- [ ] Staging still healthy on `deploy-onprem.sh` (no regression from
      migration changes)
- [ ] Customer/tenant acceptance on the Green preview (share preview URL)
- [ ] Approval recorded (branch-protection review + `release_approved: true`)
- [ ] **GO / NO-GO decision documented**
