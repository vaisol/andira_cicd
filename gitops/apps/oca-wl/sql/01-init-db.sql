-- Initialize ContractSign database

-- Multi-tenant architecture: Each tenant gets its own PostgreSQL schema for data isolation.
-- Shared data (users, tenant config) stays in 'public'. Tenant-specific data (contracts,
-- signatures, personal_data, payment info) lives in per-tenant schemas.
-- This approach supports LGPD compliance by isolating personal data per organization.

-- Create public.tenants configuration table
CREATE TABLE IF NOT EXISTS tenants (
    id SERIAL PRIMARY KEY,
    slug TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    domain TEXT NOT NULL UNIQUE,
    is_active BOOLEAN DEFAULT true,
    logo_url TEXT,
    primary_color TEXT DEFAULT '#1a1a2e',
    google_auth_enabled BOOLEAN DEFAULT false,
    instagram_auth_enabled BOOLEAN DEFAULT false,
    payment_gate_enforced BOOLEAN NOT NULL DEFAULT true,
    creator_role TEXT NOT NULL DEFAULT 'contratante',
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Create set_tenant_context function for backend middleware
CREATE OR REPLACE FUNCTION set_tenant_context(tenant_slug TEXT)
RETURNS void AS $$
BEGIN
    EXECUTE format('SET search_path = %I, public', tenant_slug);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Indexes for tenants table
CREATE INDEX IF NOT EXISTS idx_tenants_slug ON tenants(slug);
CREATE INDEX IF NOT EXISTS idx_tenants_domain ON tenants(domain);

-- Enable required extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- Create users table (base table with no dependencies)
CREATE TABLE IF NOT EXISTS users (
    id SERIAL PRIMARY KEY,
    username TEXT NOT NULL,
    email TEXT NOT NULL,
    password TEXT NOT NULL,
    full_name TEXT,
    avatar_url TEXT,
    role TEXT NOT NULL DEFAULT 'user',
    stripe_customer_id TEXT,
    tenant_slug TEXT,
    oauth_provider TEXT,
    oauth_provider_id TEXT,
    can_create_contracts BOOLEAN DEFAULT FALSE,
    can_sign_contracts BOOLEAN DEFAULT TRUE,
    failed_login_attempts INTEGER NOT NULL DEFAULT 0,
    locked_until TIMESTAMP,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- users.is_active (idempotent; re-applied on every deploy). Disabled users
-- cannot start new sessions; existing sessions stay valid until expiry.
ALTER TABLE users ADD COLUMN IF NOT EXISTS is_active BOOLEAN NOT NULL DEFAULT TRUE;

-- Encrypted deletion audit for platform-admin user deletions (LGPD Art. 16).
-- user_id/admin_id stay plaintext for querying; reason + snapshot are PQC-encrypted.
CREATE TABLE IF NOT EXISTS user_admin_audit (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL,
    admin_id INTEGER NOT NULL,
    acted_at TIMESTAMP NOT NULL DEFAULT NOW(),
    reason TEXT NOT NULL,
    snapshot TEXT NOT NULL
);

-- TOTP two-factor authentication (idempotent; re-applied on every deploy).
-- users is global (public schema) — shared across all tenants.
ALTER TABLE users ADD COLUMN IF NOT EXISTS totp_secret TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS totp_enabled BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE users ADD COLUMN IF NOT EXISTS totp_enabled_at TIMESTAMP;
ALTER TABLE users ADD COLUMN IF NOT EXISTS totp_last_used_step INTEGER;

CREATE TABLE IF NOT EXISTS totp_backup_codes (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    code_hash TEXT NOT NULL,
    used_at TIMESTAMP,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_totp_backup_user ON totp_backup_codes(user_id);

-- tenant_storage_accounts (public, shared): per-tenant storage credentials.
-- access_key/secret_key are PQC-encrypted at rest and never logged.
CREATE TABLE IF NOT EXISTS tenant_storage_accounts (
    id SERIAL PRIMARY KEY,
    tenant_slug TEXT NOT NULL UNIQUE,
    bucket_name TEXT NOT NULL,
    access_key TEXT NOT NULL,
    secret_key TEXT NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Create personal_data table (depends on users)
CREATE TABLE IF NOT EXISTS personal_data (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    profissao TEXT NOT NULL,
    whatsapp TEXT NOT NULL,
    rg TEXT NOT NULL,
    cpf TEXT NOT NULL,
    endereco TEXT NOT NULL, -- Changed from JSONB to TEXT for PQC encryption
    estado_civil TEXT NOT NULL,
    -- Blind index columns for uniqueness checks (SHA-256 of normalized values)
    cpf_hash TEXT NOT NULL,
    rg_hash TEXT NOT NULL,
    whatsapp_hash TEXT NOT NULL,
    email_hash TEXT NOT NULL,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Create business_data table (depends on users)
CREATE TABLE IF NOT EXISTS business_data (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
    representante_legal TEXT,
    cargo_representante_legal TEXT,
    razao_social TEXT,
    cnpj TEXT,
    endereco TEXT,
    email_institucional TEXT,
    cnpj_hash TEXT NOT NULL DEFAULT '',
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Create contract_templates table (depends on users)
CREATE TABLE IF NOT EXISTS contract_templates (
    id SERIAL PRIMARY KEY,
    title TEXT NOT NULL UNIQUE,
    content TEXT NOT NULL,
    created_by INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    is_active BOOLEAN DEFAULT TRUE,
    is_public BOOLEAN DEFAULT FALSE,
    first_party_type TEXT NOT NULL DEFAULT 'pf',
    second_party_type TEXT NOT NULL DEFAULT 'pf',
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);
-- Add unique constraint idempotently for existing tables
DO $$ BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'contract_templates_title_key'
  ) THEN
    ALTER TABLE contract_templates ADD CONSTRAINT contract_templates_title_key UNIQUE (title);
  END IF;
END $$;

-- Create signatures table first (depends only on users)
CREATE TABLE IF NOT EXISTS signatures (
    id SERIAL PRIMARY KEY,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    signature_data TEXT NOT NULL,
    ip_address TEXT,
    email TEXT,
    full_name TEXT,
    jwt_token TEXT,
    latitude TEXT,
    longitude TEXT,
    signature_type TEXT DEFAULT 'undefined' CHECK (signature_type IN ('creator', 'second_party', 'undefined')),
    signed_at TIMESTAMP NOT NULL DEFAULT NOW(),
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Create contracts table (depends on users, contract_templates, and signatures)
CREATE TABLE IF NOT EXISTS contracts (
    id SERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    content TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'draft',
    created_by INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW(),
    expires_at TIMESTAMP,
    template_id INTEGER REFERENCES contract_templates(id) ON DELETE SET NULL,
    first_party_type TEXT NOT NULL DEFAULT 'pf',
    second_party_type TEXT NOT NULL DEFAULT 'pf',
    creator_role TEXT NOT NULL DEFAULT 'contratante',
    payment_required BOOLEAN DEFAULT TRUE,
    payment_amount INTEGER NOT NULL DEFAULT 0,
    payment_description TEXT NOT NULL DEFAULT 'Contract payment',
    payment_currency TEXT DEFAULT 'USD',
    creator_signature_id INTEGER,
    second_party_signature_id INTEGER,
    signed_pdf_url TEXT,
    audit_hash TEXT
);

-- Add comment to explain the purpose of the audit_hash column
COMMENT ON COLUMN contracts.audit_hash IS 'SHA-256 hash of contract body + creator signature + second party signature for auditing purposes';

-- Create contract_attachments table (depends on contracts)
CREATE TABLE IF NOT EXISTS contract_attachments (
    id SERIAL PRIMARY KEY,
    contract_id INTEGER NOT NULL REFERENCES contracts(id) ON DELETE CASCADE,
    original_name VARCHAR(255) NOT NULL,
    storage_key TEXT NOT NULL,
    mime_type VARCHAR(64) NOT NULL,
    size_bytes INTEGER NOT NULL,
    sha256 VARCHAR(64) NOT NULL,
    page_count INTEGER NOT NULL,
    sort_order INTEGER NOT NULL,
    scan_status VARCHAR(16) NOT NULL DEFAULT 'clean',
    scan_engine VARCHAR(32) NOT NULL,
    scanned_at TIMESTAMP,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_contract_attachments_contract ON contract_attachments(contract_id);
CREATE UNIQUE INDEX IF NOT EXISTS uq_contract_attachments_order ON contract_attachments(contract_id, sort_order);

-- contract_audit_events (per-tenant, immutable audit trail). The app role gets
-- INSERT + SELECT only; UPDATE/DELETE are revoked in onprem/03-create-app-role.sh.
-- recipient_hash is a SHA-256 of the recipient email — the email itself is
-- never stored.
CREATE TABLE IF NOT EXISTS contract_audit_events (
    id SERIAL PRIMARY KEY,
    contract_id INTEGER NOT NULL REFERENCES contracts(id) ON DELETE CASCADE,
    event_type TEXT NOT NULL,
    recipient_hash TEXT,
    actor_ip TEXT,
    payload JSONB,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_contract_audit_events_contract ON contract_audit_events(contract_id);

-- email_outbox (per-tenant, durable): reliable email delivery with retries.
CREATE TABLE IF NOT EXISTS email_outbox (
    id SERIAL PRIMARY KEY,
    tenant_slug TEXT NOT NULL,
    to_hash TEXT NOT NULL,
    template TEXT NOT NULL,
    params JSONB NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    attempts INTEGER NOT NULL DEFAULT 0,
    next_attempt_at TIMESTAMP NOT NULL DEFAULT NOW(),
    last_error TEXT,
    created_at TIMESTAMP NOT NULL DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_email_outbox_status_next ON email_outbox(status, next_attempt_at);

-- Add contract_id to signatures after contracts table exists
ALTER TABLE signatures ADD COLUMN IF NOT EXISTS contract_id INTEGER REFERENCES contracts(id) ON DELETE CASCADE;
-- Ensure contract_id is NOT NULL to match the Drizzle schema definition
ALTER TABLE signatures ALTER COLUMN contract_id SET NOT NULL;

-- Create second_party_info table (depends on contracts and personal_data)
CREATE TABLE IF NOT EXISTS second_party_info (
    id SERIAL PRIMARY KEY,
    contract_id INTEGER NOT NULL REFERENCES contracts(id) ON DELETE CASCADE,
    email TEXT,
    phone TEXT,
    full_name TEXT,
    personal_data_id INTEGER REFERENCES personal_data(id) ON DELETE SET NULL,
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW()
);

-- Create share_tokens table (share-link registry: issue/revoke/use audit, B3a)
CREATE TABLE IF NOT EXISTS share_tokens (
    jti TEXT PRIMARY KEY,
    contract_id INTEGER NOT NULL REFERENCES contracts(id),
    created_by INTEGER NOT NULL REFERENCES users(id),
    expires_at TIMESTAMPTZ NOT NULL,
    revoked_at TIMESTAMPTZ,
    revoked_by INTEGER,
    used_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_share_tokens_contract_id ON share_tokens(contract_id);

-- Create vouchers table (voucher payment credits: tenant-scoped, code = canonical UPPERCASE)
CREATE TABLE IF NOT EXISTS vouchers (
    id SERIAL PRIMARY KEY,
    code TEXT UNIQUE NOT NULL,
    share_limit INTEGER,
    valid_until TIMESTAMPTZ NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT true,
    created_by INTEGER,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Create voucher_redemptions table (voucher redemption audit, depends on vouchers and contracts)
CREATE TABLE IF NOT EXISTS voucher_redemptions (
    id SERIAL PRIMARY KEY,
    voucher_id INTEGER NOT NULL REFERENCES vouchers(id),
    contract_id INTEGER NOT NULL REFERENCES contracts(id),
    redeemed_by INTEGER NOT NULL,
    redeemed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_voucher_redemptions_voucher_id ON voucher_redemptions(voucher_id);
CREATE INDEX IF NOT EXISTS idx_voucher_redemptions_contract_id ON voucher_redemptions(contract_id);
-- V1: at most one redemption per contract (double-redeem idempotency backstop).
CREATE UNIQUE INDEX IF NOT EXISTS idx_voucher_redemptions_contract_uniq ON voucher_redemptions(contract_id);

-- Create payments table (depends on contracts and users)
CREATE TABLE IF NOT EXISTS payments (
    id SERIAL PRIMARY KEY,
    contract_id INTEGER NOT NULL REFERENCES contracts(id) ON DELETE CASCADE,
    user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    amount INTEGER NOT NULL,
    status TEXT NOT NULL,
    stripe_payment_intent_id TEXT,
    stripe_customer_id TEXT,
    provider TEXT DEFAULT 'stripe',
    pix_txid TEXT,
    currency TEXT DEFAULT 'USD',
    created_at TIMESTAMP NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP NOT NULL DEFAULT NOW(),
    metadata JSONB
);

-- Create otp_codes table (public schema — shared across tenants for auth/signature verification)
CREATE TABLE IF NOT EXISTS otp_codes (
    id SERIAL PRIMARY KEY,
    email TEXT NOT NULL,
    code TEXT NOT NULL,
    purpose TEXT NOT NULL,
    expires_at TIMESTAMP NOT NULL,
    used BOOLEAN DEFAULT false NOT NULL,
    attempts INTEGER DEFAULT 0 NOT NULL,
    created_at TIMESTAMP DEFAULT NOW() NOT NULL
);

-- Migration for existing databases: add the brute-force attempt counter
ALTER TABLE otp_codes ADD COLUMN IF NOT EXISTS attempts INTEGER DEFAULT 0 NOT NULL;

-- Migration for existing databases: track when a code was successfully verified/consumed
ALTER TABLE otp_codes ADD COLUMN IF NOT EXISTS used_at TIMESTAMP;

-- Per-tenant password-reset/signature OTP isolation (same email may now exist
-- on multiple tenants): new codes carry the tenant; legacy NULL rows expire
-- naturally (10-15 min TTL) and are never matched by tenant-scoped lookups.
ALTER TABLE otp_codes ADD COLUMN IF NOT EXISTS tenant_slug TEXT;

-- Add foreign key constraints for signature references in contracts (already defined in table creation)
-- These are kept as a reminder of the relationships

-- Create indexes for better performance
CREATE INDEX IF NOT EXISTS idx_users_email ON users(email);
CREATE INDEX IF NOT EXISTS idx_otp_codes_email_purpose ON otp_codes(email, purpose);
CREATE INDEX IF NOT EXISTS idx_users_username ON users(username);
-- Per-tenant account uniqueness (2026-11-17). Existing databases still carry
-- the legacy global UNIQUE constraints from the original CREATE TABLE — drop
-- them (the backing indexes go with the constraints) and rebuild uniqueness
-- per tenant. NULLS NOT DISTINCT keeps platform admins (tenant_slug NULL)
-- globally unique. Idempotent on every deploy.
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_email_key;
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_username_key;
DROP INDEX IF EXISTS users_email_key;
DROP INDEX IF EXISTS users_username_key;
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_tenant
    ON users (email, tenant_slug) NULLS NOT DISTINCT;
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_username_tenant
    ON users (username, tenant_slug) NULLS NOT DISTINCT;
-- One tenant_admin per tenant, enforced at the DB level (TOCTOU-proof).
-- Partial: regular users may share a tenant_slug freely.
CREATE UNIQUE INDEX IF NOT EXISTS idx_users_one_tenant_admin
    ON users (tenant_slug) NULLS NOT DISTINCT
    WHERE role = 'tenant_admin';
CREATE INDEX IF NOT EXISTS idx_personal_data_user_id ON personal_data(user_id);
CREATE INDEX IF NOT EXISTS idx_personal_data_cpf ON personal_data(cpf);
CREATE INDEX IF NOT EXISTS idx_contracts_created_by ON contracts(created_by);
CREATE INDEX IF NOT EXISTS idx_contracts_status ON contracts(status);
CREATE INDEX IF NOT EXISTS idx_contracts_template_id ON contracts(template_id);
CREATE INDEX IF NOT EXISTS idx_signatures_contract_id ON signatures(contract_id);
CREATE INDEX IF NOT EXISTS idx_signatures_user_id ON signatures(user_id);
CREATE INDEX IF NOT EXISTS idx_signatures_type ON signatures(signature_type);

-- G4: at most one second_party signature per contract. The read-then-write
-- replay guard in sign-second-party-jwt can race under concurrency; this
-- partial unique index is the backstop (23505 -> 409 ALREADY_SIGNED).
-- Creator signatures are intentionally unconstrained (PJ->PF replacement).
DELETE FROM signatures a USING signatures b
 WHERE a.signature_type = 'second_party' AND b.signature_type = 'second_party'
   AND a.contract_id = b.contract_id AND a.id < b.id;
CREATE UNIQUE INDEX IF NOT EXISTS idx_signatures_unique_second_party
 ON signatures (contract_id) WHERE signature_type = 'second_party';
CREATE INDEX IF NOT EXISTS idx_payments_contract_id ON payments(contract_id);
CREATE INDEX IF NOT EXISTS idx_payments_user_id ON payments(user_id);
CREATE INDEX IF NOT EXISTS idx_payments_status ON payments(status);

-- At most one PENDING PIX payment per contract. Guards the create/reuse race
-- and lets concurrent create requests recover by reusing the winner.
CREATE UNIQUE INDEX IF NOT EXISTS payments_pix_pending_uniq
    ON payments(contract_id)
    WHERE provider = 'pix' AND status = 'PENDING';

-- One Stripe intent can settle at most one contract.
CREATE UNIQUE INDEX IF NOT EXISTS payments_stripe_pi_uniq
    ON payments(stripe_payment_intent_id)
    WHERE stripe_payment_intent_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_second_party_contract_id ON second_party_info(contract_id);

-- Unique indexes for personal data blind hash columns (per-tenant uniqueness)
CREATE UNIQUE INDEX IF NOT EXISTS idx_personal_data_cpf_hash ON personal_data(cpf_hash);
CREATE UNIQUE INDEX IF NOT EXISTS idx_personal_data_rg_hash ON personal_data(rg_hash);
CREATE UNIQUE INDEX IF NOT EXISTS idx_personal_data_whatsapp_hash ON personal_data(whatsapp_hash);
CREATE UNIQUE INDEX IF NOT EXISTS idx_personal_data_email_hash ON personal_data(email_hash);

CREATE INDEX IF NOT EXISTS business_data_cnpj_hash_idx ON public.business_data (cnpj_hash);
DROP INDEX IF EXISTS public.business_data_cnpj_hash_unique;

-- Migration: add hash columns to existing per-tenant personal_data tables
-- Runs ALTER TABLE for each active tenant, idempotent (IF NOT EXISTS)
DO $$
DECLARE
    t RECORD;
BEGIN
    FOR t IN SELECT slug FROM tenants WHERE is_active = true LOOP
        BEGIN
            EXECUTE format('ALTER TABLE %I.personal_data ADD COLUMN IF NOT EXISTS cpf_hash TEXT NOT NULL DEFAULT '''')', t.slug);
            EXECUTE format('ALTER TABLE %I.personal_data ADD COLUMN IF NOT EXISTS rg_hash TEXT NOT NULL DEFAULT '''')', t.slug);
            EXECUTE format('ALTER TABLE %I.personal_data ADD COLUMN IF NOT EXISTS whatsapp_hash TEXT NOT NULL DEFAULT '''')', t.slug);
            EXECUTE format('ALTER TABLE %I.personal_data ADD COLUMN IF NOT EXISTS email_hash TEXT NOT NULL DEFAULT '''')', t.slug);
            EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS uq_personal_data_cpf_hash ON %I.personal_data(cpf_hash)', t.slug);
            EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS uq_personal_data_rg_hash ON %I.personal_data(rg_hash)', t.slug);
            EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS uq_personal_data_whatsapp_hash ON %I.personal_data(whatsapp_hash)', t.slug);
            EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS uq_personal_data_email_hash ON %I.personal_data(email_hash)', t.slug);
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Migration for tenant % skipped (table may not exist yet): %', t.slug, SQLERRM;
        END;
    END LOOP;
END $$;

-- NOTE: no default admin user is seeded here anymore. The built-in admin
-- (admin@oca.com) is created exclusively by onprem/02-seed-tenants.sh from
-- ADMIN_PASSWORD (fail-closed: the seeder refuses to run without one).

-- Insert sample contract template (disabled — admins create templates via UI)
-- INSERT INTO contract_templates (title, content, created_by) 
-- VALUES (
--     'Contrato de Prestação de Serviços',
--     'CONTRATO DE PRESTAÇÃO DE SERVIÇOS\n\nCONTRATANTE: [NOME_CONTRATANTE]\nCONTRATADO: [NOME_CONTRATADO]\n\nOBJETO: [DESCRIÇÃO_SERVIÇO]\nVALOR: R$ [VALOR]\nPRAZO: [PRAZO]\n\nCláusulas e condições gerais...',
--     1
-- )
-- ON CONFLICT (title) DO NOTHING;

-- Create a function to update updated_at timestamp
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ language 'plpgsql';

-- Create triggers for updated_at columns
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'update_personal_data_updated_at') THEN
    CREATE TRIGGER update_personal_data_updated_at BEFORE UPDATE ON personal_data FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
  END IF;
END $$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'update_contract_templates_updated_at') THEN
    CREATE TRIGGER update_contract_templates_updated_at BEFORE UPDATE ON contract_templates FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
  END IF;
END $$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'update_contracts_updated_at') THEN
    CREATE TRIGGER update_contracts_updated_at BEFORE UPDATE ON contracts FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
  END IF;
END $$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'update_second_party_info_updated_at') THEN
    CREATE TRIGGER update_second_party_info_updated_at BEFORE UPDATE ON second_party_info FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
  END IF;
END $$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'update_payments_updated_at') THEN
    CREATE TRIGGER update_payments_updated_at BEFORE UPDATE ON payments FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
  END IF;
END $$;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'update_signatures_updated_at') THEN
    CREATE TRIGGER update_signatures_updated_at BEFORE UPDATE ON signatures FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();
  END IF;
END $$;

-- Grant permissions (adjust as needed for your environment)
-- Note: On AWS RDS, the 'postgres' role does not exist. The master user (ocadb)
-- already has full privileges. These GRANTs are idempotent and will error
-- harmlessly on RDS; they are useful in local Docker environments.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'postgres') THEN
    GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO postgres;
    GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO postgres;
  END IF;
END $$;

-- Auto-create per-tenant schemas and clone table structures
-- Runs after all public tables and triggers are created
DO $$
DECLARE
    t RECORD;
BEGIN
    FOR t IN SELECT slug FROM tenants WHERE is_active = true LOOP
        -- Create tenant schema if it does not exist
        EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I', t.slug);

        -- Clone personal_data table (tenant-specific PII)
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.personal_data (LIKE public.personal_data INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_personal_data_updated_at ON %I.personal_data', t.slug);
        EXECUTE format('CREATE TRIGGER update_personal_data_updated_at BEFORE UPDATE ON %I.personal_data FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.business_data (LIKE public.business_data INCLUDING ALL)', t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %I.business_data (cnpj_hash)', 'business_data_cnpj_hash_idx', t.slug);
        EXECUTE format('DROP INDEX IF EXISTS %I.business_data_cnpj_hash_unique', t.slug);
        EXECUTE format('ALTER TABLE %I.business_data ADD COLUMN IF NOT EXISTS email_institucional TEXT', t.slug);

        -- Clone contract_templates table (per-tenant isolation)
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contract_templates (LIKE public.contract_templates INCLUDING ALL)', t.slug);
        EXECUTE format('ALTER TABLE %I.contract_templates ADD COLUMN IF NOT EXISTS is_public BOOLEAN DEFAULT false', t.slug);
        EXECUTE format('ALTER TABLE %I.contract_templates ADD COLUMN IF NOT EXISTS first_party_type TEXT NOT NULL DEFAULT ''pf''', t.slug);
        EXECUTE format('ALTER TABLE %I.contract_templates ADD COLUMN IF NOT EXISTS second_party_type TEXT NOT NULL DEFAULT ''pf''', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_contract_templates_updated_at ON %I.contract_templates', t.slug);
        EXECUTE format('CREATE TRIGGER update_contract_templates_updated_at BEFORE UPDATE ON %I.contract_templates FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        -- Clone contracts table
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contracts (LIKE public.contracts INCLUDING ALL)', t.slug);
        EXECUTE format('ALTER TABLE %I.contracts ADD COLUMN IF NOT EXISTS payment_currency TEXT DEFAULT ''USD''', t.slug);
        EXECUTE format('ALTER TABLE %I.contracts ADD COLUMN IF NOT EXISTS first_party_type TEXT NOT NULL DEFAULT ''pf''', t.slug);
        EXECUTE format('ALTER TABLE %I.contracts ADD COLUMN IF NOT EXISTS second_party_type TEXT NOT NULL DEFAULT ''pf''', t.slug);
        EXECUTE format('ALTER TABLE %I.contracts ADD COLUMN IF NOT EXISTS creator_role TEXT NOT NULL DEFAULT ''contratante''', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_contracts_updated_at ON %I.contracts', t.slug);
        EXECUTE format('CREATE TRIGGER update_contracts_updated_at BEFORE UPDATE ON %I.contracts FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        -- Clone contract_attachments table (per-tenant isolation)
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contract_attachments (LIKE public.contract_attachments INCLUDING ALL)', t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS idx_contract_attachments_contract ON %I.contract_attachments(contract_id)', t.slug);
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS uq_contract_attachments_order ON %I.contract_attachments(contract_id, sort_order)', t.slug);

        -- Clone contract_audit_events + email_outbox (async pipeline)
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.contract_audit_events (LIKE public.contract_audit_events INCLUDING ALL)', t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS idx_contract_audit_events_contract ON %I.contract_audit_events(contract_id)', t.slug);
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.email_outbox (LIKE public.email_outbox INCLUDING ALL)', t.slug);
        EXECUTE format('CREATE INDEX IF NOT EXISTS idx_email_outbox_status_next ON %I.email_outbox(status, next_attempt_at)', t.slug);

        -- Clone signatures table
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.signatures (LIKE public.signatures INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_signatures_updated_at ON %I.signatures', t.slug);
        EXECUTE format('CREATE TRIGGER update_signatures_updated_at BEFORE UPDATE ON %I.signatures FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);
        -- G4: LIKE ... INCLUDING ALL does not copy indexes, so recreate the
        -- second_party double-sign backstop per tenant (dedupe + unique index).
        EXECUTE format('DELETE FROM %I.signatures a USING %I.signatures b WHERE a.signature_type = ''second_party'' AND b.signature_type = ''second_party'' AND a.contract_id = b.contract_id AND a.id < b.id', t.slug, t.slug);
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS idx_signatures_unique_second_party ON %I.signatures (contract_id) WHERE signature_type = ''second_party''', t.slug);

        -- Clone second_party_info table
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.second_party_info (LIKE public.second_party_info INCLUDING ALL)', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_second_party_info_updated_at ON %I.second_party_info', t.slug);
        EXECUTE format('CREATE TRIGGER update_second_party_info_updated_at BEFORE UPDATE ON %I.second_party_info FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);

        -- Clone share_tokens table (share-link revocation registry, B3a)
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.share_tokens (LIKE public.share_tokens INCLUDING ALL)', t.slug);

        -- Clone vouchers + voucher_redemptions tables (voucher payment credits)
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.vouchers (LIKE public.vouchers INCLUDING ALL)', t.slug);
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.voucher_redemptions (LIKE public.voucher_redemptions INCLUDING ALL)', t.slug);
        -- V1: LIKE ... INCLUDING ALL does not copy indexes, so recreate the
        -- one-redemption-per-contract backstop per tenant schema.
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS idx_voucher_redemptions_contract_uniq ON %I.voucher_redemptions (contract_id)', t.slug);

        -- Clone payments table
        EXECUTE format('CREATE TABLE IF NOT EXISTS %I.payments (LIKE public.payments INCLUDING ALL)', t.slug);
        EXECUTE format('ALTER TABLE %I.payments ADD COLUMN IF NOT EXISTS provider TEXT DEFAULT ''stripe''', t.slug);
        EXECUTE format('ALTER TABLE %I.payments ADD COLUMN IF NOT EXISTS pix_txid TEXT', t.slug);
        EXECUTE format('ALTER TABLE %I.payments ADD COLUMN IF NOT EXISTS currency TEXT DEFAULT ''USD''', t.slug);
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS payments_pix_pending_uniq ON %I.payments(contract_id) WHERE provider = ''pix'' AND status = ''PENDING''', t.slug);
        EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS payments_stripe_pi_uniq ON %I.payments(stripe_payment_intent_id) WHERE stripe_payment_intent_id IS NOT NULL', t.slug);
        EXECUTE format('DROP TRIGGER IF EXISTS update_payments_updated_at ON %I.payments', t.slug);
        EXECUTE format('CREATE TRIGGER update_payments_updated_at BEFORE UPDATE ON %I.payments FOR EACH ROW EXECUTE FUNCTION update_updated_at_column()', t.slug);
    END LOOP;
END $$;

-- Migration: add OAuth columns to users table (idempotent)
ALTER TABLE users ADD COLUMN IF NOT EXISTS oauth_provider TEXT;
ALTER TABLE users ADD COLUMN IF NOT EXISTS oauth_provider_id TEXT;

-- Migration: add OAuth toggle columns to tenants table (idempotent)
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS google_auth_enabled BOOLEAN DEFAULT false;
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS instagram_auth_enabled BOOLEAN DEFAULT false;

-- Per-tenant payment-gate switch (idempotent; re-applied on every deploy).
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS payment_gate_enforced BOOLEAN NOT NULL DEFAULT true;

-- Per-tenant contract creator role (idempotent; re-applied on every deploy).
ALTER TABLE public.tenants ADD COLUMN IF NOT EXISTS creator_role TEXT NOT NULL DEFAULT 'contratante';

-- Migration: add is_public column to contract_templates (idempotent)
ALTER TABLE public.contract_templates ADD COLUMN IF NOT EXISTS is_public BOOLEAN DEFAULT false;

-- Migration: add party type columns to contract_templates and contracts (idempotent)
ALTER TABLE public.contract_templates ADD COLUMN IF NOT EXISTS first_party_type TEXT NOT NULL DEFAULT 'pf';
ALTER TABLE public.contract_templates ADD COLUMN IF NOT EXISTS second_party_type TEXT NOT NULL DEFAULT 'pf';
ALTER TABLE public.contracts ADD COLUMN IF NOT EXISTS first_party_type TEXT NOT NULL DEFAULT 'pf';
ALTER TABLE public.contracts ADD COLUMN IF NOT EXISTS second_party_type TEXT NOT NULL DEFAULT 'pf';
ALTER TABLE public.contracts ADD COLUMN IF NOT EXISTS creator_role TEXT NOT NULL DEFAULT 'contratante';

-- Migration: add can_create_contracts to users table (idempotent)
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS can_create_contracts BOOLEAN DEFAULT FALSE;
ALTER TABLE public.users ADD COLUMN IF NOT EXISTS can_sign_contracts BOOLEAN DEFAULT TRUE;

-- Migration: add PIX / multi-currency columns (idempotent)
ALTER TABLE public.contracts ADD COLUMN IF NOT EXISTS payment_currency TEXT DEFAULT 'USD';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS provider TEXT DEFAULT 'stripe';
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS pix_txid TEXT;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS currency TEXT DEFAULT 'USD';

-- Display table information
\dt

SELECT 'ContractSign database initialized successfully!' as status;