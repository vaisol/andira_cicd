# Hardened Chromium sandbox — web/document inspection policy

**When:** rendering untrusted web content, screenshots of third-party pages,
document preview (HTML→PDF), and future browser-tool actions of the AI
runtime. Chromium here = the headless browser service, never the user's
desktop browser.

## Absolute rules

1. **`--no-sandbox` is FORBIDDEN in any production path.** A process that
   requires it is misconfigured and must fail closed. The legacy dev-only
   chrome sidecar (`oca_wl/server/services/chromeService.ts`) already refuses
   to run under `NODE_ENV=production` — the same rule applies cluster-wide.
2. Every browser process runs inside its own container with:
   `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`,
   `seccompProfile: RuntimeDefault`, `readOnlyRootFilesystem: true`,
   tmpfs `/tmp` with `noexec,nosuid`.
3. Untrusted content is never rendered in a context that shares cookies,
   storage, or network identity with the platform or a tenant.

## Required launch flags

See `policies/examples/chromium-wrapper.sh` for the enforced wrapper:

| Flag | Why |
|---|---|
| `--headless=new` | no display surface |
| `--disable-gpu --disable-software-rasterizer` | no GPU access |
| `--no-first-run --no-default-browser-check --disable-sync --disable-extensions --disable-plugins` | no profile/persistence, no extension surface |
| `--user-data-dir=<tmpfs dir>` | per-session profile on memory-backed tmpfs, wiped on exit |
| `--disable-background-networking --disable-component-update` | no silent traffic |
| `--disable-dev-shm-usage` | shm not required |
| `--allow-running-insecure-content` (absent) | never allow mixed content |
| `--disable-features=Translate,MediaRouter` | fewer network surfaces |

## Network & file access isolation

- Browser pods route egress through the egress-proxy allowlist
  (`policies/egress-allowlist.md`); direct pod egress is denied by policy.
- For fully offline document inspection (preferred): the page/data is staged
  into the pod first, then the browser runs with `--host-resolver-rules="MAP * ~NOTFOUND, EXCLUDE localhost"` so DNS resolves nothing except localhost.
- `file://` access: disabled for http(s) pages (Chromium default); the
  wrapper only permits `file:///data/inspect` (the staged-input dir) and
  mounts it read-only via bwrap when the task is untrusted.
- Downloads are redirected to the tmpfs profile dir and are treated as
  untrusted output (re-scanned before use).

## Deployment notes

- One browser service per task class (inspection, screenshots) — never the
  app pod; crash isolation and per-task cgroups.
- Health/readiness must not require network (`/json/version` on localhost).
- Chromium major version is pinned in the build (`chrome/Dockerfile` in
  oca_wl uses an explicit tag); upgrades ride the normal Blue-Green pipeline
  and pass the image-scan gate.
