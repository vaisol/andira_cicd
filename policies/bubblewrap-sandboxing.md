# Bubblewrap (bwrap) — isolated command/parser execution policy

**When:** any server-side execution of untrusted input — shell/command parsing,
file-format parsing (docx/pdf/xml), tool-call executors (future AI runtime),
and one-shot batch jobs. Applies inside the k3s cluster as a dedicated
container (or RuntimeClass) and locally during development/ops.

**Where it does NOT apply:** trusted in-app code paths that never cross a
security boundary (plain Express routes), and anything already isolated by the
Kubernetes pod boundary (cap-drop/readonly root are enforced at pod level too).

## Mandatory bwrap profile properties

Every bwrap invocation in this platform must provide, at minimum:

| Control | Required flag(s) | Rationale |
|---|---|---|
| New namespaces, no privilege | `--unshare-all` | fresh user/pid/ipc/uts/cgroup namespaces |
| Die with parent | `--die-with-parent` | no orphans when the caller dies |
| New session | `--new-session` | no tty/session escape |
| Minimal FS | `--ro-bind /usr /usr`, `--ro-bind /bin /bin`, `--ro-bind /lib /lib`, `--ro-bind /lib64 /lib64` | only code required to run; app filesystem NOT mounted |
| Private tmp | `--tmpfs /tmp` (mount options `nosuid,noexec,nodev`) | scratch space, no exec, wiped on exit |
| Private proc | `--proc /proc` | pid isolation |
| Minimal dev | `--dev /dev` | no host devices beyond null/zero/urandom |
| Work dir | `--bind <workdir> <workdir> --chdir <workdir>` | input/output staging only |
| Capability drop | `--cap-drop ALL` | even in the new user ns |
| UID remap | `--uid 65534 --gid 65534` | nobody inside |
| seccomp | `--seccomp <fd>` (bwrap >= 0.9) with profile | deny mount/ptrace/keyctl by default |
| Network | `--unshare-net` | **default deny** — see network section |
| Resource cap | run under `systemd-run --scope -p MemoryMax=… -p CPUQuota=…` or cgroup | fork bombs / memory exhaustion |

Seccomp profile source: `policies/examples/bwrap-seccomp.json` (default-deny
with allowlist for read/write/exit/brk and the parser's syscalls).

## Network policy

- **Default: `--unshare-net`** (no network). Applies to parsers, HTML/XML
  sanitizers, PDF text extraction, image processing.
- **Explicit egress only:** a task that must reach the network runs bwrap
  **with** netns but from a container whose egress is restricted by the
  egress-proxy allowlist (`policies/egress-allowlist.md`). Never both unshare
  the netns AND inherit the host network.
- DNS is also denied by default (`--unshare-net` implies no /etc/resolv.conf
  leak once the sandbox root omits it).

## Enforcement in the deployment pipeline

- The release-policy promotion gate (`gitops/apps/oca-wl/analysis-templates.yaml`)
  blocks cutover unless `sandbox_profile_version >= min_sandbox_profile_version`
  — bump `min_` in `release-metadata.yaml` when this policy changes and the
  release pipeline stamps the new version.
- Wrapper script: `policies/examples/bwrap-runner.sh` — call it from tool
  executors; it refuses to run if any mandatory flag is missing.
- Sandboxed workloads run as k8s pods with `seccompProfile: RuntimeDefault`,
  `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`,
  `readOnlyRootFilesystem: true` — bwrap is the inner layer, the pod is the
  outer layer.

## Known limits (do not rely on bwrap alone)

- bwrap user namespaces are disabled on some kernels/hosts — the runner must
  fail closed if `bwrap --unshare-all` cannot create a user ns.
- bwrap does not constrain the outer pod; combine with pod security context
  and resource limits, never as a replacement.
- Files passed INTO the sandbox are a boundary: mount them read-only and
  treat the sandbox output as untrusted (re-validate after parsing).
