BEGIN;
CREATE TABLE IF NOT EXISTS gatewong.api_keys (
    id text PRIMARY KEY,
    tenant_id char(12) NOT NULL,
    owner_id char(12) NOT NULL,
    project text NOT NULL,
    prefix text NOT NULL,
    digest bytea UNIQUE NOT NULL CHECK (octet_length(digest) = 32),
    created_at timestamptz NOT NULL DEFAULT now(),
    expires_at timestamptz,
    revoked_at timestamptz
);
CREATE INDEX IF NOT EXISTS api_keys_tenant_owner ON gatewong.api_keys (tenant_id, owner_id);
CREATE TABLE IF NOT EXISTS gatewong.key_aliases (
    key_id text NOT NULL REFERENCES gatewong.api_keys(id),
    alias_id text NOT NULL REFERENCES gatewong.aliases(id),
    PRIMARY KEY (key_id, alias_id)
);
CREATE OR REPLACE VIEW gatewong.key_details AS
SELECT k.id, k.tenant_id, k.owner_id, k.project, k.prefix, k.created_at, k.expires_at, k.revoked_at,
       k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now()) AS active,
       ARRAY(SELECT alias_id FROM gatewong.key_aliases WHERE key_id = k.id ORDER BY alias_id) AS alias_ids
FROM gatewong.api_keys k;
COMMIT;
