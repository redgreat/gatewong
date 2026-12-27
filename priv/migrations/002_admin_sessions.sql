BEGIN;
-- 管理台会话：令牌只存摘要，过期即失效。
CREATE TABLE IF NOT EXISTS gatewong.admin_sessions (
    token_digest bytea NOT NULL,
    user_id char(12) NOT NULL,
    tenant_id char(12) NOT NULL,
    csrf_token text NOT NULL,
    expires_at timestamptz NOT NULL,
    CONSTRAINT pk_admin_sessions PRIMARY KEY (token_digest),
    CONSTRAINT chk_admin_sessions_token_digest CHECK (octet_length(token_digest) = 32)
);
CREATE INDEX IF NOT EXISTS non_admin_sessions_expires_at ON gatewong.admin_sessions (expires_at);

COMMENT ON TABLE gatewong.admin_sessions IS '系统域_管理台会话';
COMMENT ON COLUMN gatewong.admin_sessions.token_digest IS '会话令牌摘要';
COMMENT ON COLUMN gatewong.admin_sessions.user_id IS '登录用户ID';
COMMENT ON COLUMN gatewong.admin_sessions.tenant_id IS '租户ID';
COMMENT ON COLUMN gatewong.admin_sessions.csrf_token IS '跨站请求伪造令牌';
COMMENT ON COLUMN gatewong.admin_sessions.expires_at IS '过期时间';
COMMIT;
