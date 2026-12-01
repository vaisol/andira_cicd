#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════
# ANDIRA CI/CD — PRE-COMMIT SECRET GUARD
#
# Refuses any commit that would add key material, a private key, ssh key
# locations, or a credential to the repository.
#
#   ./scripts/check-no-secrets.sh            # check staged changes
#   ./scripts/check-no-secrets.sh --staged=0 # check the whole worktree
#
# Exit codes: 0 = clean, 1 = blocked (do not commit).
#
# Policy (per owner directive): never commit key locations, key material,
# or ssh access instructions. Operational access details live only in the
# local, gitignored ops runbook (docs/superpowers/).
# ═══════════════════════════════════════════════════════════════════════════
set -uo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null)" || {
    echo "check-no-secrets: not inside a git repository" >&2
    exit 1
}

if [[ "${1:-}" == "--staged=0" ]]; then
    FILES=()
    while IFS= read -r f; do
        [[ -f "$f" ]] && FILES+=("$f")
    done < <({ git ls-files; git ls-files --others --exclude-standard; } | sort -u)
else
    mapfile -t FILES < <(git diff --cached --name-only --diff-filter=ACMR)
fi

if [[ ${#FILES[@]} -eq 0 ]]; then
    echo "check-no-secrets: nothing to check."
    exit 0
fi

# Filenames that must never be tracked, wherever they sit.
DENY_NAMES='(^|/)(ssl|secrets?|keys?)/|(^|/)\.env($|\.)|(^|/)id_[a-z0-9_]+(\.pub)?$|(^|/)credentials?(\.|$)|(^|/)\.pem$|(^|/)[^/]*\.(key|pem|p12|pfx|jks|keystore|crt|csr)$|(^|/)cookies?\.(txt|json)$'

# Content patterns. Key material first — those are unambiguous.
declare -a PATTERNS=(
    'BEGIN (RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY'
    'BEGIN CERTIFICATE'
    'ssh-(ed25519|rsa|ecdsa|dss) [A-Za-z0-9+/=]{20,}'
    '(~|/home/[^/]+)/\.ssh'
    'AKIA[0-9A-Z]{16}'
    'ASIA[0-9A-Z]{16}'
    'ocid1\.[a-z0-9]+\.[a-z0-9-]{20,}'
    'ghp_[0-9a-zA-Z]{30,}'
    'github_pat_[0-9a-zA-Z_]{50,}'
    'xox[abprs]-[0-9A-Za-z-]{10,}'
    'AIza[0-9A-Za-z_-]{30,}'
    'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
)

fail=0
for f in "${FILES[@]}"; do
    case "$f" in
        check-no-secrets.sh|*/check-no-secrets.sh|.github/workflows/secret-scan.yml|*/.github/workflows/secret-scan.yml) continue ;;
    esac

    case "$(basename "$f")" in
        *.example|*.example.*|*.sample|*.dist) continue ;;
    esac

    if [[ "$f" =~ $DENY_NAMES ]]; then
        echo "check-no-secrets: BLOCKED sensitive path '$f'" >&2
        fail=1
    fi

    for p in "${PATTERNS[@]}"; do
        while IFS= read -r line; do
            if printf '%s\n' "$line" | grep -qIE 'test|dummy|example|placeholder|redacted|not-a-real'; then
                continue
            fi
            echo "check-no-secrets: BLOCKED '$f' matches /$p/" >&2
            printf '    %s\n' "$line" | head -3 >&2
            fail=1
            break
        done < <(grep -nIE "$p" "$f" 2>/dev/null)
    done
done

if [[ $fail -ne 0 ]]; then
    cat >&2 <<'EOF'

  Commit REFUSED. Key material or credentials must never be committed.
    - Real credentials belong in .secrets/ (gitignored) or the sealed
      secrets flow — never in a tracked file.
    - SSH key locations and access how-tos live ONLY in the local,
      gitignored ops runbook (docs/superpowers/).
    - Use *.example templates for documentation.
  Unstage the offending files and try again.
EOF
    exit 1
fi

echo "check-no-secrets: OK (${#FILES[@]} file(s) scanned, no secrets)"
exit 0
