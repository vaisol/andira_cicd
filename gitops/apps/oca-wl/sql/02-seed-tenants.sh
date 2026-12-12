#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════
# OCA WEB PLATFORM — ON-PREMISES TENANT SEEDER
# Registers the tenants from $TENANT_SLUGS in public.tenants and clones every
# per-tenant table into their schemas (idempotent, safe to re-run).
#
# Runs automatically at first boot via docker-entrypoint-initdb.d
# (right after 01-init-db.sql) and is re-run by scripts/deploy-onprem.sh on
# every deploy so new tenants added to TENANT_SLUGS are provisioned even on
# pre-existing volumes.
#
# Works inside the postgres container (socket, trust auth) OR on a host with
# psql by exporting POSTGRES_USER/POSTGRES_DB/PGPASSWORD and running:
#   bash onprem/02-seed-tenants.sh
# ═══════════════════════════════════════════════════════════════════════
set -euo pipefail

DOMAIN_NAME="${DOMAIN_NAME:-localhost}"
TENANT_SLUGS="${TENANT_SLUGS:-andira,acme}"
DB_USER="${POSTGRES_USER:-ocadb}"
DB_NAME="${POSTGRES_DB:-ocadb}"
# Least-privilege app role (see .superpowers/sdd/security/postgres-role-design.md):
# tenant schemas created here are granted USAGE to this role when it exists.
APP_DB_USER="${APP_DB_USER:-oca_app}"
if [[ ! "$APP_DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "[seed] APP_DB_USER='$APP_DB_USER' is not a valid PostgreSQL identifier." >&2
    exit 1
fi
# On-prem only: this seeder is the SOLE creator of the built-in admin
# (admin@oca.com) — init-db.sql no longer seeds a default-credential row.
# Fail closed: without ADMIN_PASSWORD there is nothing safe to seed, so abort
# instead of ever bootstrapping a known/hardcoded password. Escaped for SQL
# single-quote safety.
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"
if [[ -z "$ADMIN_PASSWORD" ]]; then
    echo "[seed] ADMIN_PASSWORD is empty or unset — refusing to seed the built-in admin." >&2
    echo "[seed] Generate one with scripts/onprem-setup.sh or set ADMIN_PASSWORD in .env.onprem, then re-run." >&2
    exit 1
fi
ADMIN_PASSWORD_SQL="${ADMIN_PASSWORD//\'/\'\'}"

# Tenant slug validation: slugs are interpolated into SQL AND used as schema
# names and filesystem paths, so restrict them to a safe identifier shape
# BEFORE any SQL is built (a slug like '../evil' or 'x;DROP' could otherwise
# escape the SQL literal or the schema quoting). The regex makes single
# quotes impossible, so '${s}' interpolation below stays safe.
IFS=',' read -ra _VALIDATE_SLUGS <<< "$TENANT_SLUGS"
for s in "${_VALIDATE_SLUGS[@]}"; do
    s="$(echo "$s" | xargs)"
    [[ -z "$s" ]] && continue
    if [[ ! "$s" =~ ^[A-Za-z0-9_-]{1,63}$ ]]; then
        echo "[seed] Invalid tenant slug '$s' in TENANT_SLUGS (allowed: ^[A-Za-z0-9_-]{1,63}$)." >&2
        exit 1
    fi
done

if ! command -v psql >/dev/null 2>&1; then
    echo "[seed] psql not found in PATH" >&2
    exit 1
fi

# ─── Build the SQL from the configured slug list ────────────────────────
gen_sql() {
    local i=0 total=0 slugs=()
    IFS=',' read -ra slugs <<< "$TENANT_SLUGS"
    for s in "${slugs[@]}"; do
        s="$(echo "$s" | xargs)"
        [[ -n "$s" ]] && total=$((total + 1))
    done
    if [[ $total -eq 0 ]]; then
        return 0
    fi

    echo "BEGIN;"
    echo "INSERT INTO public.tenants (slug, name, domain, is_active, primary_color)"
    echo "VALUES"
    for s in "${slugs[@]}"; do
        s="$(echo "$s" | xargs)"
        [[ -z "$s" ]] && continue
        i=$((i + 1))
        local comma=","
        [[ $i -eq $total ]] && comma=""
        echo "  ('${s}', '${s}', '${s}.${DOMAIN_NAME}', true, '#1a1a2e')${comma}"
    done
    echo "ON CONFLICT (slug) DO UPDATE SET domain = EXCLUDED.domain, is_active = true, updated_at = NOW();"

    cat <<'CLONE'
-- Clone public table structures into every active tenant schema.
-- Mirrors the DO-block from init-db.sql so it also works on pre-existing
-- volumes (where init-db.sql ran before any tenant existed).
DO $$
DECLARE
    t RECORD;
BEGIN
    FOR t IN SELECT slug FROM public.tenants WHERE is_active = true LOOP
        EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.personal_data (LIKE public.personal_data INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_personal_data_updated_at ON %I.personal_data', t.slug);
        EXECUTE format('CREATE TRIGGER update_personal_data_updated_at BEFORE UPDATE ON %I.personal_data FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contract_templates (LIKE public.contract_templates INCLUDING ALL)', t.slug);
        EXECUTE format('ALTER TABLE %I.contract_templates ADD COLUMN IF NOT EXISTS is_public BOOLEAN DEFAULT false', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_contract_templates_updated_at ON %I.contract_templates', t.slug);
        EXECUTE format('CREATE TRIGGER update_contract_templates_updated_at BEFORE UPDATE ON %I.contract_templates FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contracts (LIKE public.contracts INCLUDING ALL)', t.slug);
        EXECUTE format('ALTER TABLE %I.contracts ADD COLUMN IF NOT EXISTS creator_role TEXT NOT NULL DEFAULT ''contratante''', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_contracts_updated_at ON %I.contracts', t.slug);
        EXECUTE format('CREATE TRIGGER update_contracts_updated_at BEFORE UPDATE ON %I.contracts FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contract_attachments (
          id SERIAL PRIMARY KEY,
          contract_id INTEGER NOT NULL REFERENCES %I.contracts(id) ON DELETE CASCADE,
          original_name VARCHAR(255) NOT NULL,
          storage_key TEXT NOT NULL,
          mime_type VARCHAR(64) NOT NULL,
          size_bytes INTEGER NOT NULL,
          sha256 VARCHAR(64) NOT NULL,
          page_count INTEGER NOT NULL,
          sort_order INTEGER NOT NULL,
          scan_status VARCHAR(16) NOT NULL DEFAULT ''clean'',
          scan_engine VARCHAR(32) NOT NULL,
          scanned_at TIMESTAMP,
          created_at TIMESTAMP NOT NULL DEFAULT NOW()
        )', t.slug, t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS idx_contract_attachments_contract ON %I.contract_attachments(contract_id)', t.slug);
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS uq_contract_attachments_order ON %I.contract_attachments(contract_id, sort_order)', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contract_audit_events (
          id SERIAL PRIMARY KEY,
          contract_id INTEGER NOT NULL REFERENCES %I.contracts(id) ON DELETE CASCADE,
          event_type TEXT NOT NULL,
          recipient_hash TEXT,
          actor_ip TEXT,
          payload JSONB,
          created_at TIMESTAMP NOT NULL DEFAULT NOW()
        )', t.slug, t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS idx_contract_audit_events_contract ON %I.contract_audit_events(contract_id)', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.email_outbox (
          id SERIAL PRIMARY KEY,
          tenant_slug TEXT NOT NULL,
          to_hash TEXT NOT NULL,
          template TEXT NOT NULL,
          params JSONB NOT NULL,
          status TEXT NOT NULL DEFAULT ''pending'',
          attempts INTEGER NOT NULL DEFAULT 0,
          next_attempt_at TIMESTAMP NOT NULL DEFAULT NOW(),
          last_error TEXT,
          created_at TIMESTAMP NOT NULL DEFAULT NOW()
        )', t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS idx_email_outbox_status_next ON %I.email_outbox(status, next_attempt_at)', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.signatures (LIKE public.signatures INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_signatures_updated_at ON %I.signatures', t.slug);
        EXECUTE format('CREATE TRIGGER update_signatures_updated_at BEFORE UPDATE ON %I.signatures FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);
        -- G4: LIKE ... INCLUDING ALL does not copy indexes, so recreate the
        -- second_party double-sign backstop per tenant (dedupe + unique index).
        EXECUTE format('DELETE FROM %I.signatures a USING %I.signatures b WHERE a.signature_type = ''second_party'' AND b.signature_type = ''second_party'' AND a.contract_id = b.contract_id AND a.id < b.id', t.slug, t.slug);
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS idx_signatures_unique_second_party ON %I.signatures (contract_id) WHERE signature_type = ''second_party''', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.second_party_info (LIKE public.second_party_info INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_second_party_info_updated_at ON %I.second_party_info', t.slug);
        EXECUTE format('CREATE TRIGGER update_second_party_info_updated_at BEFORE UPDATE ON %I.second_party_info FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.share_tokens (LIKE public.share_tokens INCLUDING ALL)', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.vouchers (LIKE public.vouchers INCLUDING ALL)', t.slug);
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.voucher_redemptions (LIKE public.voucher_redemptions INCLUDING ALL)', t.slug);
        -- V1: LIKE ... INCLUDING ALL does not copy indexes, so recreate the
        -- one-redemption-per-contract backstop per tenant schema.
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS idx_voucher_redemptions_contract_uniq ON %I.voucher_redemptions (contract_id)', t.slug);

        -- Voucher seeds: these INSERTs run inside the per-tenant clone loop,
        -- so they execute for every tenant schema the loop visits; the IF
        -- guard below restricts them to the 'andira' schema. ANDIRA-1210 is
        -- the internal testing voucher and SESI-ODONTO belongs to the SESI
        -- pilot, both under andira's tenant. Idempotent.
        IF t.slug = 'andira' THEN
            EXECUTE format('INSERT INTO %I.vouchers (code, share_limit, valid_until) VALUES (''ANDIRA-1210'', NULL, ''2027-01-30T23:59:59Z'') ON CONFLICT (code) DO NOTHING', t.slug);
            EXECUTE format('INSERT INTO %I.vouchers (code, share_limit, valid_until) VALUES (''SESI-ODONTO'', 200, ''2027-01-30T23:59:59Z'') ON CONFLICT (code) DO NOTHING', t.slug);
        END IF;

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.payments (LIKE public.payments INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_payments_updated_at ON %I.payments', t.slug);
        EXECUTE format('CREATE TRIGGER update_payments_updated_at BEFORE UPDATE ON %I.payments FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);
    END LOOP;
END $$;
CLONE

    # tenant_storage_accounts is shared (public schema), not per-tenant:
    # one storage account per tenant_slug. Cloned/kept in sync with
    # init-db.sql so pre-existing volumes get it on the next deploy.
    cat <<'SQL'
CREATE TABLE IF NOT EXISTS public.tenant_storage_accounts (
    id SERIAL PRIMARY KEY,
    tenant_slug TEXT NOT NULL UNIQUE,
    bucket_name TEXT NOT NULL,
    access_key TEXT NOT NULL,
    secret_key TEXT NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);
SQL

    # Least-privilege app role: USAGE on every active tenant schema. Guarded by
    # a pg_roles check because on FIRST boot this script runs before
    # 03-create-app-role.sh creates the role. Idempotent; 03 re-grants on every
    # deploy anyway, so a missed grant here heals on the next deploy.
    cat <<SQL
DO \$\$
DECLARE
    t RECORD;
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${APP_DB_USER}') THEN
        FOR t IN SELECT slug FROM public.tenants WHERE is_active = true LOOP
            EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', t.slug, '${APP_DB_USER}');
        END LOOP;
    END IF;
END \$\$;
SQL

    # On-prem admin credential seed — idempotent WITHOUT an ON CONFLICT
    # target: the global unique constraints on users.email/username are
    # dropped by init-db.sql in favor of composite (col, tenant_slug) indexes,
    # so PostgreSQL can no longer infer a conflict target from the bare email
    # column. Insert the platform admin (tenant_slug NULL) only when absent,
    # then ALWAYS rotate the password to the current ADMIN_PASSWORD
    # (guaranteed non-empty by the fail-closed guard at the top of this
    # script).
    echo "CREATE EXTENSION IF NOT EXISTS pgcrypto;"
    echo "INSERT INTO public.users (username, email, password, full_name, role)"
    echo "SELECT 'admin', 'admin@oca.com', crypt('${ADMIN_PASSWORD_SQL}', gen_salt('bf', 10)), 'System Administrator', 'admin'"
    echo "WHERE NOT EXISTS (SELECT 1 FROM public.users WHERE email = 'admin@oca.com' AND tenant_slug IS NULL);"
    echo "UPDATE public.users SET password = crypt('${ADMIN_PASSWORD_SQL}', gen_salt('bf', 10)), updated_at = NOW()"
    echo "WHERE email = 'admin@oca.com' AND tenant_slug IS NULL;"

    echo "COMMIT;"
}

# ─── Apply ────────────────────────────────────────────────────────────────
# Inside the postgres container the entrypoint db is initialized and local
# socket auth trusts the POSTGRES_USER. Set these env vars when calling from
# the host (e.g. docker compose exec -T postgres env POSTGRES_USER=... ...).
SQL="$(gen_sql)"
echo "[seed] tenants='${TENANT_SLUGS}' domain='${DOMAIN_NAME}' db='${DB_NAME}' user='${DB_USER}'"
echo "[seed] built-in admin password seeded from ADMIN_PASSWORD (value not printed)"
psql -v ON_ERROR_STOP=1 -U "${DB_USER}" -d "${DB_NAME}" -q -c "$SQL"
echo "[seed] done."