# Network egress allowlist policy

Two enforcement layers. The OCI security list (Terraform) is IP-based and
coarse; the in-cluster proxy is the domain-accurate layer.

## Layer 1 — OCI security list (coarse, already in Terraform)

- Ingress: SSH 22 + kube API 6443 from the staging CIDR only. Nothing else.
  Application traffic enters exclusively via the outbound Cloudflare Tunnel.
- Egress: TCP 443/80, DNS (53 tcp+udp), NTP (123), ICMP. Everything else is
  denied at the network boundary.

## Layer 2 — egress proxy (domain-accurate, in-cluster)

Deployed as a cluster addon before AI/tool traffic is allowed:

| Rule | Value |
|---|---|
| Default | deny |
| oca_wl app endpoints | Google/Instagram OAuth, ViaCEP, Stripe, hCaptcha, PIX gateway, SMTP relay |
| Model/tool endpoints | pinned provider hosts only (e.g. `api.openai.com`, `api.anthropic.com`, local gateway `litellm` service) — no wildcards, no `*` |
| Browser inspection | default deny; `--host-resolver-rules="MAP * ~NOTFOUND"` for offline tasks |
| DNS | proxy resolves FQDNs; pods cannot bypass (CoreDNS still reachable for in-cluster names) |

## Rules

1. A service that needs egress gets a named allowlist entry
   (`policies/examples/egress-policy.yaml`) reviewed like code; a release
   that adds endpoints must bump `guardrail_policy_version` and pass the
   `release-policy` promotion gate.
2. IP-based security-list rules are NOT a substitute for domain rules —
   OCI egress stays coarse by design (tunnel/registry/apt need 443).
3. Sandboxed/browser pods: no direct egress; offline-first
   (`bubblewrap-sandboxing.md`, `chromium-hardening.md`).
4. The proxy logs (host, tenant, bytes) — audit trail for egress incidents.
