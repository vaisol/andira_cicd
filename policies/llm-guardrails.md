# LLM isolation & sensitive-data guardrails

Applies the moment any LLM/AI runtime (LiteLLM gateway, local models,
embeddings/vector store, tool execution) joins the deployment — and defines
the gates that already exist in the release pipeline. The current oca_wl app
has no LLM surface; these rules are enforced by policy + pipeline gates and
become code obligations when AI features ship.

## 1. Tenant/session isolation

| Surface | Rule |
|---|---|
| Prompts / context assembly | Every prompt and context window is assembled inside the tenant's ALS scope (`server/middleware/tenant.ts` pattern); cross-tenant content can never be concatenated into one context. |
| Memory / vector store | Per-tenant collections or a tenant_id filter column enforced at the storage layer (never "trust the query"); similarity search scoped by tenant in the same transaction/ALS run. |
| Tool execution context | Tools run with the tenant's identity and the session's sandbox; a tool from tenant A cannot read tenant B's files (bwrap bind mounts are per-session). |
| Caching | Model response caches keyed on (tenant, session, prompt-hash) — never shared across tenants; purge on account deletion (LGPD erase must reach the cache and vector store). |
| Sessions | LLM sessions inherit the app session lifecycle (12h absolute cap) and rate limits. |

## 2. Secrets / PII in prompts and context

- **Pre-inference redaction (mandatory):** detect and redact credentials
  (key patterns: `sk-…`, `AKIA…`, `ocid1.…` tokens, private keys), CPF/CNPJ,
  email/phone where not operationally required — via `policies/examples/guardrail-policy.yaml`
  `pre_inference.redaction` rules — before the prompt leaves the pod.
- Redacted values are replaced with typed placeholders (`{{PII_CPF_1}}`) and
  restored **only** in output if the policy allows.
- Context is built from explicitly allowlisted fields; "paste anything into
  the prompt" paths are rejected at the API boundary.
- Logs: raw prompts never logged; hashed prompt fingerprints allowed.

## 3. Prompt-injection containment

- Instruction hierarchy: system > policy > tool output > user input. Tool
  outputs and retrieved documents are wrapped in delimited, labeled blocks
  and declared untrusted — they may never issue instructions.
- Tool-call validation: only allowlisted tools per session capability; tool
  args validated with zod schemas; injected tool calls detected by schema +
  frequency (see `guardrail-policy.yaml` `injection` section).
- Output-only zones: documents being summarized are presented as data, not
  instructions; templates are escaped (existing `templateEscape.ts` pattern).
- Detection: classifier flags (a) "ignore previous instructions" patterns,
  (b) attempts to exfiltrate via tool calls, (c) encoded/obfuscated prompts.
  On HIT → block the tool, drop injected segments, escalate a policy event.

## 4. Post-inference guardrails (policy-based release blocking)

- **Post-inference policy check** re-scans model output for PII/secret
  leakage (detection must not be evadable by formatting), refusal of
  injection attempts, and egress-validation before any tool executes.
- Violations: block response / abort tool run, record an audit event, and if
  the violation class is Critical (secret egress), block the tenant's AI
  capability until review.
- **Release blocking:** `guardrail_policy_version` is stamped per release and
  the promotion `release-policy` gate rejects any release below
  `min_guardrail_policy_version` (`gitops/apps/oca-wl/release-metadata.yaml`).
  Guardrail policy changes are code-reviewed like app changes.

## 5. Network egress & zero-retention routing

- Model/tool egress: only via the egress-proxy allowlist
  (`policies/egress-allowlist.md`) — pinned provider endpoints, no wildcards.
- **Routing table** (see `guardrail-policy.yaml` `routing`): tenants requiring
  zero-data-retention (LGPD-sensitive) are pinned to providers with
  retention=off / isolated deployments; telemetry/analytics sharing and
  prompt caching are disabled for those routes at the gateway level.
- Regional pinning: no cross-region model routing for sensitive tenants
  without an explicit data-transfer agreement.

## 6. Audit

- Every inference: (tenant, session, model, prompt_hash, tool_calls,
  policy_version, verdict) — hashed/redacted only, LGPD-erasable.
- Guardrail hits feed the same Prometheus surface (`/metrics`) and page the
  operator on Critical classes.
