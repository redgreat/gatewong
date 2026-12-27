BEGIN;
CREATE TABLE IF NOT EXISTS gatewong.admin_sessions (
    token_digest bytea PRIMARY KEY CHECK (octet_length(token_digest) = 32),
    user_id char(12) NOT NULL,
    tenant_id char(12) NOT NULL,
    csrf_token text NOT NULL,
    expires_at timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS admin_sessions_expires_at ON gatewong.admin_sessions (expires_at);
COMMIT;
