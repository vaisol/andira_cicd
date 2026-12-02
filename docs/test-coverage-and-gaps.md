# Test coverage & gap analysis — oca_wl (SESI-simplified production branch)

Full-suite evaluation run 2026-11-30 on branch `sesi-odonto-attachment-fake`
(head 746934b). Two research passes (backend + frontend/CI-CD); every gap is
anchored to file:line evidence.

## 1. Current state (verified by execution)

| Suite | Command | Files | Tests | Result |
|---|---|---|---|---|
| Server | `npx vitest run` in `server/` | 246 (243 ran, 3 skipped) | 2145 (2125 pass, 20 skip) | green |
| Client | `npx vitest run --mode dev` in `client/` | 117 | 849 pass | green |
| Root bash | `npm test` (nginx script tests) | 2 | 2 | **not run in CI** |

- The 3 skipped server files are DB integration suites gated on
  `TEST_DATABASE_URL` (tenant search_path, PIX race, share-token isolation).
- CI (`ci-tests.yml`) runs them against a `postgres:16-alpine` service, but
  the explicit integration step names only 2 of the 3 files — so
  `share-tokens-isolation.integration.test.ts` is not in the dedicated gate
  (it still runs once inside the full suite step) and the other two run twice.

## 2. What is well covered

**Backend:** JWT alg pinning + none-alg e2e; sessions (12h LGPD cap, rolling
30min, store-failure); TOTP (RFC 6238 vectors, atomicity); OTP hardening;
OAuth failure paths (state/CSRF/account-takeover, timeouts); tenant isolation
(Host allowlist, lookalike 403, X-Forwarded-Host spoof, search_path —
integration-gated); IDOR guards (contract/sign/associate); PIX idempotency +
lost-settlement race (real-PG integration); Stripe webhook (bad sig, replay,
23505); CSRF global + stateless + per-route; sanitization/injection waves
(DOMPurify, XML unwrap, SQLi, prototype pollution); error-leak prevention on
15+ routes; 23 of 24 rate limiters have real 429 trip tests; PQC/KEK
(ML-KEM-768 hybrid, key versioning, rotate-kek helpers); LGPD erase.

**Frontend:** auth flows (401 redirect + exemptions, 429 login UX, CSRF
retry); contract creation wizard (second-party search/confirm/pin, missing
data popups, creator role); sign page (double-submit, no-refetch-after-sign
regression for 2nd party — dd0615f, 409 non-JSON fallbacks, closed-window
calm view); share modal (39 tests: popup-blocker, markup-email rejection,
revoke jti); payments (PIX/Stripe/voucher, 503 STRIPE_NOT_CONFIGURED);
i18n (pt-BR/en/es parity); a11y wave 1; error boundaries (render + i18n
fallback).

## 3. Gaps: what is NOT covered and why it matters

### Backend (27 new test cases proposed)

| ID | Sev | Gap (anchor) | Why implement | Proposed tests |
|---|---|---|---|---|
| G-2 | Crit | SAVEPOINT conflict paths in sign tx (`contracts.ts:1775-1853`) — zero tests mention SAVEPOINT | This is the production safety net that lets profile collisions skip instead of failing signatures; the branch's core promise | 4 |
| G-5 | Crit | Attachment upload middleware (`upload.ts:83-100`, `.any()`, no magic-byte check) — zero bad-path tests | The branch is named after attachment handling; oversize/overcount/field-confusion behavior unpinned | 5 |
| G-6 | Crit | Fire-and-forget finalization (`contracts.ts:771-773`) only helper-tested | A rejected detached promise loses stored PDF + emails silently; route-level behavior must be pinned | 2 |
| G-1 | High | Sign-tx rollback when signature insert throws (generic error) | Partial commits = contracts in half-signed state | 2 |
| G-4 | High | `searchSecondPartyLimiter` is the only limiter without a 429 trip test | PII-decrypting endpoint, brute-forceable without a proven limiter | 2 |
| G-7 | High | Migration/seed/app-role idempotency pinned at source level but never executed twice against a real PG | Re-run safety is the deploy model's core invariant (hooks run every sync) | 3 |
| G-3 | Med | DB-down/timeout mid-route only tested on /health + login | Driver errors on data routes must not leak internals or hang | 3 |
| G-8 | Med | No zod bad-body suites for templates POST / admin config PUT | Malformed bodies should 400, not 500 | 4 |
| G-10 | Low | Awaited finalize rejection on 2nd-party sign unpinned (`contracts.ts:2051`) | Route response contract | 1 |
| G-11 | Low | LGPD export failure branch untested (`users.ts:564-565`) | Erase/export must fail safely | 1 |
| CI | — | `share-tokens-isolation` missing from the explicit integration step (`ci-tests.yml:56`) | The strongest isolation test isn't in the dedicated gate | 0 (fix +8 activated) |

### Frontend (61 new unit/component cases + 20 E2E + 3 deploy-smoke proposed)

| Sev | Gap (anchor) | Why implement | Proposed tests |
|---|---|---|---|
| Crit | Zero E2E browser coverage; Playwright absent | No end-to-end proof login→create→share→sign→PIX works | 20 (5 specs) |
| Crit | Sign associate-user 409-tolerant branch untested (`ContractSignSecondPartyJWT.tsx:449`) | Main sign path for existing users | 3 |
| Crit | CPF uniqueness 409 UI + CPF/CNPJ validators + masks untested (`validators.ts:3,46`, `PersonalDataModal.tsx:343`) | Core BR-document flows | 15 |
| Crit | Attachment client validation untested (`ContractCreate.tsx:37-44,573-575`) — only the mock path is tested | 10×10MB/MIME/magic-byte UX unpinned | 8 |
| Crit | Client lint not enforced in CI | Drift accumulates | 0 (gate) |
| High | No global `unhandledrejection`/`window.onerror` handling or tests (`main.tsx`) | Event-handler rejections silently break UX | 4 |
| High | 1st-party sign refetch-after-finalise untested (`ContractSign.tsx:89-91`) | Same class of bug dd0615f fixed for 2nd party | 2 |
| High | Templates empty state untested (`ContractCreate.tsx:843`) | New tenant = blank create page | 2 |
| High | Share double-click guard untested (`ShareContractModal.tsx:524-527`) | Duplicate share links/emails | 2 |
| High | Deploy smoke gate missing post-deploy (`deploy-client.yml`) | Broken client ships unnoticed | 3 |
| Med | 429 UX beyond login (share/create/checkout/personal-data) | Lockouts look like bugs | 3 |
| Med | 403 denied-state UI for admin/tenant | Security states must be visible | 3 |
| Med | Contracts-delete 409 UI | Confusing failure | 2 |
| Med | a11y wave 2 (sign/share/checkout keyboard+roles) | LGPD-adjacent accessibility obligations | 10 |
| Med | i18n key parity en↔pt-BR↔es (beyond es-completeness) | Missing keys fall back silently | 3 |
| Low | Theme application untested; WhatsApp-only pinned recipient | Cosmetic/edge | 4 |

### CI/CD pipeline gaps (current state)

- No E2E stage, no lint step for client, root bash tests not in CI,
  no migration idempotency job, no image scanning (Trivy), no bundle-size or
  coverage thresholds, `deploy-client.yml` has no post-deploy health gate.
- **Adopted in this repo:** the production pipeline template
  (`templates/oca-wl-build-production.yml`) implements lint enforcement,
  all 3 integration files, a 2× migration idempotency job, secret scan, and
  CI-side Trivy gating; promotion-time gates (smoke/scan/policy) run
  in-cluster via Argo Rollouts AnalysisTemplates. Remaining recommended:
  Playwright E2E smoke (staging), bundle budget, coverage thresholds.

## 4. Expected new tests (summary)

| Category | New cases |
|---|---|
| Backend unit/integration gaps (G-1..G-11) | **27** |
| Backend integration activated by CI fix (share-tokens + dedup) | +8 |
| Frontend unit/component | **61** |
| E2E (Playwright smoke specs) | **20** |
| Deploy smoke gate | **3** |
| Root bash scripts into CI | 2 (activation) |
| **Total new/activated tests** | **~121** |

Plus non-test gates: client lint, coverage threshold, bundle budget, Trivy
scan (CI + cluster), branch protection review. Priority order for
implementation: G-2, G-5, G-6 (Critical) → G-4, G-1, G-7 (High) → E2E smoke →
the rest, tracked per release with the existing suite numbering.
