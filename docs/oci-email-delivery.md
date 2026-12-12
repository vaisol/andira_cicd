# OCI Email Delivery runbook (production)

Replaces Brevo as the outbound SMTP relay for `onlinecertifiedagreement.com`.
Scope: DNS authentication (SPF, DKIM, DMARC), OCI Email Delivery setup, and the
app/sealed-secret changes. Nothing here is applied automatically — DNS and OCI
resources are created by an operator (see "Why manual").

## Facts verified against Oracle docs (2026-12)

- Email Delivery is available in all commercial regions, but **approved senders
  are regional**. The app runs in `sa-saopaulo-1`; create the Email Domain and
  Approved Sender there. SMTP credentials are global; the SMTP endpoint is regional.
- SPF (Americas): `v=spf1 include:rp.oracleemaildelivery.com ~all`
- DKIM: OCI generates a CNAME for a selector **you choose**, of the form
  `<selector>.<domain>.dkim.<region>.oracleemaildelivery.com`. There is no
  generic value to pre-publish — copy it from the OCI console after creating the key.
- SMTP: ports 25 / 587 (STARTTLS) / 465 (implicit TLS); TLS 1.2 required.
  Endpoint example: `smtp.email.sa-saopaulo-1.oci.oraclecloud.com`.
  Username is the OCI user OCID; password is generated once.
- Free allowance: 3,000 emails/month, but an **Always Free-only tenancy has a
  0/day send limit**. Sending requires a Trial (200/24h) or Pay As You Go
  (default 50k/24h) tenancy. Confirm the tenancy type before cutover.
- ALWAYS use TLS; OCI rejects plaintext submissions.

## 1. OCI console (region: sa-saopaulo-1)

1. Developer Services → Application Integration → **Email Delivery** →
   **Email Domains** → Create:
   - Domain: `onlinecertifiedagreement.com`
   - Compartment: the prod compartment
2. Open the domain → **DKIM** → **Add DKIM** → **Add new DKIM**.
   - Selector: `selector1` (satisfies scanners that probe common selectors).
     Rotation-friendly alternative: `oci-brazil-20261211` — valid, but
     common-selector scanners may still report "DKIM not detected" until they
     parse a real message.
   - Generate the DKIM record. Copy the **CNAME name** and **CNAME target**.
   - Keep the record active while Brevo is still configured (Brevo uses its own
     selectors, so the two do not conflict).
3. **Approved Senders** → Create:
   - `noreply@onlinecertifiedagreement.com` (must exactly match
     `EMAIL_FROM_ADDRESS`; a display name is fine, the address must be approved)
   - Region `sa-saopaulo-1`
   - Use **View SPF** to confirm the Americas value above and the Return-Path host.
4. **Configuration** → note the **Public endpoint**. Expected:
   `smtp.email.sa-saopaulo-1.oci.oraclecloud.com`.
5. Identity → Users → (the sending user) → **SMTP Credentials** →
   Generate. Copy the username (`ocid1.user.…`) and password (shown once).
   This user needs permission to use Email Delivery.

## 2. Cloudflare DNS (zone `onlinecertifiedagreement.com`)

| Type | Name | Value | Proxy |
| --- | --- | --- | --- |
| TXT | `@` | `v=spf1 include:rp.oracleemaildelivery.com ~all` | n/a |
| TXT | `_dmarc` | `v=DMARC1; p=quarantine; pct=100; rua=mailto:vitor.aisolutions@gmail.com; adkim=r; aspf=r; fo=1` | n/a |
| CNAME | `<selector>._domainkey` | `<OCI-generated target>` (e.g. `selector1.onlinecertifiedagreement.com.dkim.sa-saopaulo-1.oracleemaildelivery.com`) | **DNS only (grey cloud)** |

Rules:

- Exactly **one** SPF TXT record at `@`. A second `v=spf1` record causes a
  `permerror`. The existing `brevo-code:…` TXT is unrelated and may remain.
- Keep DMARC in its own TXT record (do not merge with SPF).
- DKIM CNAME must be **DNS only**; a proxied CNAME breaks validation.
- No MX record is needed — this domain only sends.
- Verify propagation (DoH):
  ```bash
  curl -s 'https://cloudflare-dns.com/dns-query?name=onlinecertifiedagreement.com&type=TXT' -H 'accept: application/dns-json'
  curl -s 'https://cloudflare-dns.com/dns-query?name=_dmarc.onlinecertifiedagreement.com&type=TXT' -H 'accept: application/dns-json'
  curl -s 'https://cloudflare-dns.com/dns-query?name=selector1._domainkey.onlinecertifiedagreement.com&type=CNAME' -H 'accept: application/dns-json'
  ```
- DMARC starts at `p=quarantine`. After 2–4 weeks of clean aggregate reports
  (`rua`), tighten to `p=reject`. `p=none` does not stop spoofing.

## 3. App configuration (local `.secrets/prod.env`, never committed)

Set/confirm these values, then re-seal:

```dotenv
SMTP_HOST=smtp.email.sa-saopaulo-1.oci.oraclecloud.com
SMTP_PORT=587
SMTP_SECURE=false
SMTP_USER=ocid1.user.oc1..<redacted>
SMTP_PASSWORD=<generated-once>
EMAIL_FROM_ADDRESS=noreply@onlinecertifiedagreement.com
EMAIL_DISTRIBUTION_ENABLED=true
```

- 587 + `SMTP_SECURE=false` uses STARTTLS (the app enforces `requireTLS`).
  For implicit TLS use `SMTP_PORT=465`, `SMTP_SECURE=true`.
- `EMAIL_DISTRIBUTION_ENABLED=true` is the kill-switch; leaving it `false`
  (or unset? unset means enabled) skips every send. Set it explicitly.
- `EMAIL_FROM_ADDRESS` must be an Approved Sender, or OCI rejects the message.

Seal and deploy:

```bash
cd /home/ubuntu/products/andira_cicd
./scripts/kube-tunnel.sh up          # if not already running
./scripts/seal-secrets.sh            # rewrites gitops/apps/oca-wl/sealed-secret.yaml
git status                           # review; no plaintext secrets may be staged
# commit + push sealed-secret.yaml (operator action), then:
kubectl -n oca-wl rollout restart rollout/oca-wl
kubectl -n oca-wl rollout status rollout/oca-wl
```

Never print `SMTP_PASSWORD` in logs/chat. The file is mode 0600 and gitignored;
only the SealedSecret is committed.

## 4. Verification

1. TLS reachability:
   ```bash
   openssl s_client -starttls smtp -connect smtp.email.sa-saopaulo-1.oci.oraclecloud.com:587 -brief </dev/null
   ```
2. Send a real message through the app (create/finalise a contract, or use the
   app's email service). Then in the recipient inbox → "Show original":
   - `SPF: pass`
   - `DKIM: pass` with `d=onlinecertifiedagreement.com` and `s=selector1`
   - `DMARC: pass`
3. DKIM scanners that only probe a fixed list of selectors are not authoritative;
   a valid `DKIM-Signature` in a delivered message is. If a scanner must pass,
   keep the selector at a common name such as `selector1`.
4. Check OCI Email Delivery → domain shows **DKIM signing: Active** and the
   approved sender shows **SPF: verified**.
5. Watch the first sends for `550`/`554` rejections (unapproved sender, missing
   DKIM) in server logs.

## 5. Rollback

- Immediate stop: set `EMAIL_DISTRIBUTION_ENABLED=false` in `.secrets/prod.env`,
  `./scripts/seal-secrets.sh`, commit/push, restart the Rollout.
- Brevo remains configured but disabled; leave its `brevo-code` TXT in place
  until OCI is verified.
- DNS rollback: restore the previous SPF/DMARC/DKIM records. Do not delete DKIM
  until the provider is fully switched.

## Why manual (not automated here)

- The oracle-oci MCP session used during this change defaults to `ap-sydney-1`
  and has no compartment binding; creating a São Paulo Email Domain + approved
  sender requires the prod compartment OCID and region-scoped credentials.
- DKIM CNAME targets and SMTP passwords are generated per tenancy/user and must
  not be invented or placed in chat.
- DNS lives in Cloudflare; the operator applies the three records above.
