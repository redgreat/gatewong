BEGIN;
CREATE SEQUENCE IF NOT EXISTS gatewong.ak;

-- 访问密钥：只存摘要，前缀用于展示，租户内可签发多把。
CREATE TABLE IF NOT EXISTS gatewong.api_keys (
    id char(12) NOT NULL DEFAULT ('AK' || lpad(nextval('gatewong.ak')::varchar, 10, '0')),
    tenant_id char(12) NOT NULL,
    owner_id char(12) NOT NULL,
    project text NOT NULL,
    prefix text NOT NULL,
    digest bytea NOT NULL,
    expires_at timestamptz,
    revoked_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_api_keys PRIMARY KEY (id),
    CONSTRAINT uni_api_keys_digest UNIQUE (digest),
    CONSTRAINT chk_api_keys_digest CHECK (octet_length(digest) = 32)
);
CREATE INDEX IF NOT EXISTS non_api_keys_tenant_owner ON gatewong.api_keys (tenant_id, owner_id);
CREATE OR REPLACE TRIGGER api_keys_lastupdate BEFORE UPDATE ON gatewong.api_keys
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.api_keys IS '基础信息_访问密钥';
COMMENT ON COLUMN gatewong.api_keys.id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.api_keys.tenant_id IS '租户ID';
COMMENT ON COLUMN gatewong.api_keys.owner_id IS '归属用户ID';
COMMENT ON COLUMN gatewong.api_keys.project IS '项目名称';
COMMENT ON COLUMN gatewong.api_keys.prefix IS '密钥前缀(用于展示)';
COMMENT ON COLUMN gatewong.api_keys.digest IS '密钥摘要';
COMMENT ON COLUMN gatewong.api_keys.expires_at IS '过期时间(空为永不过期)';
COMMENT ON COLUMN gatewong.api_keys.revoked_at IS '吊销时间';
COMMENT ON COLUMN gatewong.api_keys.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.api_keys.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.api_keys.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.api_keys.created_user IS '创建人';
COMMENT ON COLUMN gatewong.api_keys.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.api_keys.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.api_keys.deleted IS '是否删除(否/是)';

-- 密钥可用的模型别名授权关系。
CREATE TABLE IF NOT EXISTS gatewong.key_aliases (
    key_id char(12) NOT NULL,
    alias_id char(12) NOT NULL,
    CONSTRAINT pk_key_aliases PRIMARY KEY (key_id, alias_id),
    CONSTRAINT fk_key_aliases_key FOREIGN KEY (key_id)
        REFERENCES gatewong.api_keys(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_key_aliases_alias FOREIGN KEY (alias_id)
        REFERENCES gatewong.aliases(id) ON DELETE RESTRICT ON UPDATE RESTRICT
);

COMMENT ON TABLE gatewong.key_aliases IS '基础信息_密钥模型授权';
COMMENT ON COLUMN gatewong.key_aliases.key_id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.key_aliases.alias_id IS '模型别名ID';

CREATE OR REPLACE VIEW gatewong.key_details AS
SELECT k.id, k.tenant_id, k.owner_id, k.project, k.prefix, k.created_at, k.expires_at, k.revoked_at,
       k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now()) AS active,
       ARRAY(SELECT alias_id FROM gatewong.key_aliases WHERE key_id = k.id ORDER BY alias_id) AS alias_ids
FROM gatewong.api_keys k;

COMMENT ON VIEW gatewong.key_details IS '访问密钥详情视图';
COMMIT;
