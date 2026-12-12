#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════
# OCA WEB PLATFORM — ON-PREMISES LEAST-PRIVILEGE APP ROLE
# Creates (or refreshes) the DML-only application role `oca_app` and its
# grants, and owns the one piece of runtime DDL (public.sessions).
#
# The API server connects as `oca_app`: SELECT/INSERT/UPDATE/DELETE on every
# public + tenant table, USAGE/SELECT on sequences (SERIAL nextval) and
# EXECUTE on functions. No CREATE, no DDL, no role management, NOT SUPERUSER.
# `ocadb` (POSTGRES_USER) stays the bootstrap/migrator superuser and is the
# only role that ever creates objects, so ALTER DEFAULT PRIVILEGES FOR ROLE
# ocadb makes every future object (including tenant schemas cloned by the
# seeder) usable by the app automatically.
#
# Idempotent — safe to run on every deploy and at first boot
# (docker-entrypoint-initdb.d, right after 01-init-db.sql and
# 02-seed-tenants.sh). Runs inside the postgres container (socket auth) OR on
# a host with psql by exporting POSTGRES_USER/POSTGRES_DB/APP_DB_PASSWORD.
#
# Design: .superpowers/sdd/security/postgres-role-design.md
# ═══════════════════════════════════════════════════════════════════════
set -euo pipefail

DB_USER="${POSTGRES_USER:-ocadb}"
DB_NAME="${POSTGRES_DB:-ocadb}"
APP_DB_USER="${APP_DB_USER:-oca_app}"
APP_DB_PASSWORD="${APP_DB_PASSWORD:-}"

APP_PASSWORD_SQL="${APP_DB_PASSWORD//\'/\'\'}"

# ─── Build the SQL ───────────────────────────────────────────────────────
gen_sql() {
    # public.sessions — the table connect-pg-simple used to create at boot
    # (createTableIfMissing). Copied EXACTLY from connect-pg-simple's
    # table.sql with tableName='sessions'; the migrator owns it now.
    cat <<'SQL'
-- ── sessions table (migrator-owned; the app only DMLs it) ──────────────
CREATE TABLE IF NOT EXISTS public.sessions (
    sid varchar NOT NULL COLLATE "default",
    sess json NOT NULL,
    expire timestamp(6) NOT NULL
) WITH (OIDS=FALSE);
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'public.sessions'::regclass AND conname = 'session_pkey'
    ) THEN
        ALTER TABLE public.sessions ADD CONSTRAINT session_pkey PRIMARY KEY (sid) NOT DEFERRABLE INITIALLY IMMEDIATE;
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS "IDX_session_expire" ON public.sessions (expire);

SQL

    # ── Role (idempotent; ALTER re-syncs password + attributes every run) ──
    cat <<SQL
-- ── app role ────────────────────────────────────────────────────────────
DO \$\$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${APP_DB_USER}') THEN
        CREATE ROLE ${APP_DB_USER} LOGIN PASSWORD '${APP_PASSWORD_SQL}' NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS;
    END IF;
END \$\$;
ALTER ROLE ${APP_DB_USER} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD '${APP_PASSWORD_SQL}';

GRANT CONNECT ON DATABASE "${DB_NAME}" TO "${APP_DB_USER}";

-- ── public schema (DML only, no CREATE) ────────────────────────────────
GRANT USAGE ON SCHEMA public TO "${APP_DB_USER}";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO "${APP_DB_USER}";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO "${APP_DB_USER}";
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO "${APP_DB_USER}";

-- ── every active tenant schema (re-run every deploy: heals any schema
--    added since the last refresh). Guarded per schema: a tenant row whose
--    schema is missing (e.g. created outside the seeder) must not abort the
--    whole refresh — the seeder owns schema creation. ────────────────────
DO \$\$
DECLARE
    t RECORD;
BEGIN
    FOR t IN SELECT slug FROM public.tenants WHERE is_active = true LOOP
        IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = t.slug) THEN
            EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', t.slug, '${APP_DB_USER}');
            EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA %I TO %I', t.slug, '${APP_DB_USER}');
            EXECUTE format('GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA %I TO %I', t.slug, '${APP_DB_USER}');
            -- Per-table grants below use unqualified names, so point the
            -- search_path at this tenant's schema first.
            EXECUTE format('SET search_path TO %I, public', t.slug);
            -- contract_audit_events is an immutable audit trail: the app role
            -- gets INSERT + SELECT only, and UPDATE/DELETE are revoked at the
            -- DB layer (enforced here, not in application code).
            EXECUTE format('GRANT INSERT, SELECT ON contract_audit_events TO oca_app');
            EXECUTE format('REVOKE UPDATE, DELETE ON contract_audit_events FROM oca_app');
            -- email_outbox is the durable outbox: full DML for the dispatcher.
            EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON email_outbox TO oca_app');
        END IF;
    END LOOP;
END \$\$;

-- ── future objects created by the migrator (global defaults: apply in
--    every schema, including tenant schemas cloned by the seeder) ────────
ALTER DEFAULT PRIVILEGES FOR ROLE "${DB_USER}" GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO "${APP_DB_USER}";
ALTER DEFAULT PRIVILEGES FOR ROLE "${DB_USER}" GRANT USAGE, SELECT ON SEQUENCES TO "${APP_DB_USER}";
ALTER DEFAULT PRIVILEGES FOR ROLE "${DB_USER}" GRANT EXECUTE ON FUNCTIONS TO "${APP_DB_USER}";
SQL
}

# ─── Apply ────────────────────────────────────────────────────────────────
# Inside the postgres container the entrypoint db is initialized and local
# socket auth trusts the POSTGRES_USER. Set these env vars when calling from
# the host (e.g. docker compose exec -T postgres env APP_DB_PASSWORD=... ...).
apply() {
    # ─── Fail-closed validation (before any psql call) ───────────────────
    if [[ -z "$APP_DB_PASSWORD" ]]; then
        echo "[app-role] APP_DB_PASSWORD is empty — refusing to create/refresh the app role with a blank password." >&2
        echo "[app-role] Re-run scripts/onprem-setup.sh to generate it." >&2
        exit 1
    fi
    if [[ ! "$APP_DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "[app-role] APP_DB_USER='$APP_DB_USER' is not a valid PostgreSQL identifier." >&2
        exit 1
    fi
    if [[ ! "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "[app-role] DB_NAME='$DB_NAME' is not a valid PostgreSQL identifier." >&2
        exit 1
    fi
    if [[ ! "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "[app-role] POSTGRES_USER='$DB_USER' is not a valid PostgreSQL identifier." >&2
        exit 1
    fi
    if ! command -v psql >/dev/null 2>&1; then
        echo "[app-role] psql not found in PATH" >&2
        exit 1
    fi

    local SQL
    SQL="$(gen_sql)"
    echo "[app-role] db='${DB_NAME}' migrator='${DB_USER}' role='${APP_DB_USER}'"
    psql -v ON_ERROR_STOP=1 -U "${DB_USER}" -d "${DB_NAME}" -q -c "$SQL"
    echo "[app-role] done."
}

# Sourcing (tests) only defines gen_sql; execution applies the SQL.
if [[ "${BASH_SOURCE[0]:-}" == "${0}" ]]; then
    apply
fi
