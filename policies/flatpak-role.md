# Flatpak — role and limitations

Flatpak is a **desktop/client distribution and permission** technology. Its
place in this platform is limited, and misusing it as a server-side sandbox
is a security anti-pattern.

## Where Flatpak is appropriate

1. **Desktop companion apps** (client tooling for operators/agents): packaging
   an Andira desktop client as a Flatpak gives per-app sandboxing, dependency
   pinning, and update channels for end-user devices.
2. **Portal-based permissions for GUI apps**: file pickers, printing, and
   screen sharing go through xdg-desktop-portals — the user grants access per
   interaction instead of the app getting broad OS permissions.

## Where Flatpak is NOT appropriate (use bwrap/containers instead)

- **Server-side isolation of untrusted multi-tenant workloads.** Flatpak's
  model is one app per user session with portal-mediated (human) consent.
  A service processing many tenants' untrusted content has no "user" to
  mediate a permission dialog, and portals do not exist on headless servers.
- **Replacing Kubernetes pod security or bwrap for tool execution.** The
  server-side layers are: pod security context (seccomp/caps/readonly root) →
  bwrap namespace isolation (`policies/bubblewrap-sandboxing.md`) → egress
  proxy. Flatpak adds nothing on the server and would only obscure the
  boundary.
- **Multi-version runtimes for server images.** Nixpacks (Nix) already gives
  deterministic, pinned dependencies; layering flatpak runtimes on top would
  create two competing supply chains.

## Practical rules

- If a server-side task says "run it under flatpak" → translate the intent:
  file access → bwrap ro-binds + tmpfs; portal-like prompts → explicit,
  audited API permissions with tenant consent records.
- Any desktop client distributed via Flatpak must still honor the same
  guardrail policies (no secret material in the bundle, network permissions
  listed, portal access only).
- This repo ships no Flatpak manifests for the server; desktop packaging (if
  ever needed) lives in the client repo, versioned with its own release
  pipeline and scanned by the same secret/scan gates.
