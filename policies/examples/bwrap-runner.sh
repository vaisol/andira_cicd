#!/usr/bin/env bash
# bwrap-runner.sh — the ONLY sanctioned entry point for isolated command
# execution. Refuses to run without the mandatory isolation profile.
# Usage: bwrap-runner.sh --workdir DIR --cmd "parser input.docx"
set -euo pipefail

WORKDIR=""
CMD=""
ALLOW_NET=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --workdir) WORKDIR="$2"; shift 2 ;;
    --cmd) CMD="$2"; shift 2 ;;
    --allow-net) ALLOW_NET=1; shift ;;
    *) echo "unknown arg: $1"; exit 2 ;;
  esac
done

[ -n "$WORKDIR" ] && [ -n "$CMD" ] || { echo "usage: --workdir DIR --cmd CMD [--allow-net]"; exit 2; }
[ -d "$WORKDIR" ] || { echo "workdir missing: $WORKDIR"; exit 2; }

command -v bwrap >/dev/null || { echo "FATAL: bwrap not installed — fail closed"; exit 1; }

# fail closed if user namespaces are unavailable
bwrap --unshare-all --true >/dev/null 2>&1 || { echo "FATAL: user namespaces unavailable"; exit 1; }

# seccomp profile is mandatory for the trusted runner; if absent -> fail closed
SECCOMP="${BWRAP_SECCOMP:-/etc/andira/bwrap-seccomp.json}"
[ -f "$SECCOMP" ] || { echo "FATAL: seccomp profile missing ($SECCOMP)"; exit 1; }
exec 9<"$SECCOMP"

ARGS=(
  --unshare-all
  --new-session
  --die-with-parent
  --proc /proc
  --dev /dev
  --tmpfs /tmp
  --ro-bind /usr /usr
  --ro-bind /bin /bin
  --ro-bind /lib /lib
  --ro-bind /lib64 /lib64
  --ro-bind "$WORKDIR" "$WORKDIR"
  --chdir "$WORKDIR"
  --cap-drop ALL
  --uid 65534
  --gid 65534
  --seccomp 9
)
if [ "$ALLOW_NET" = 0 ]; then
  ARGS+=(--unshare-net)
fi

echo "[bwrap] exec: $CMD (net=$ALLOW_NET)"
exec bwrap "${ARGS[@]}" sh -c "$CMD"
