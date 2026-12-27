BEGIN;
CREATE SEQUENCE IF NOT EXISTS gatewong.pr;
CREATE SEQUENCE IF NOT EXISTS gatewong.ch;
CREATE SEQUENCE IF NOT EXISTS gatewong.cm;
CREATE SEQUENCE IF NOT EXISTS gatewong.al;

-- 供应商：上游服务的归属方。
CREATE TABLE IF NOT EXISTS gatewong.providers (
    id char(12) NOT NULL DEFAULT ('PR' || lpad(nextval('gatewong.pr')::varchar, 10, '0')),
    name text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_providers PRIMARY KEY (id),
    CONSTRAINT uni_providers_name UNIQUE (name)
);
CREATE OR REPLACE TRIGGER providers_lastupdate BEFORE UPDATE ON gatewong.providers
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.providers IS '基础信息_供应商';
COMMENT ON COLUMN gatewong.providers.id IS '供应商ID';
COMMENT ON COLUMN gatewong.providers.name IS '供应商名称';
COMMENT ON COLUMN gatewong.providers.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.providers.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.providers.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.providers.created_user IS '创建人';
COMMENT ON COLUMN gatewong.providers.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.providers.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.providers.deleted IS '是否删除(否/是)';

-- 渠道：一条上游连接，密钥按渠道ID作为附加认证数据加密后存放。
CREATE TABLE IF NOT EXISTS gatewong.channels (
    id char(12) NOT NULL DEFAULT ('CH' || lpad(nextval('gatewong.ch')::varchar, 10, '0')),
    provider_id char(12) NOT NULL,
    name text NOT NULL,
    protocol text NOT NULL DEFAULT 'openai_compatible',
    base_url text NOT NULL,
    billing_mode text NOT NULL,
    secret_ciphertext bytea,
    secret_nonce bytea,
    secret_key_version integer,
    config_version bigint NOT NULL DEFAULT 1,
    probe_generation bigint NOT NULL DEFAULT 0,
    verified_version bigint,
    tested_at timestamptz,
    probe_error text,
    status text NOT NULL DEFAULT 'pending',
    ever_activated boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_channels PRIMARY KEY (id),
    CONSTRAINT uni_channels_provider_name UNIQUE (provider_id, name),
    CONSTRAINT fk_channels_provider FOREIGN KEY (provider_id)
        REFERENCES gatewong.providers(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_channels_protocol CHECK (protocol IN ('openai_compatible')),
    CONSTRAINT chk_channels_billing_mode CHECK (billing_mode IN ('metered', 'subscription')),
    CONSTRAINT chk_channels_secret_nonce CHECK (secret_nonce IS NULL OR octet_length(secret_nonce) = 12),
    CONSTRAINT chk_channels_secret_key_version CHECK (secret_key_version IS NULL OR secret_key_version > 0),
    CONSTRAINT chk_channels_status CHECK (status IN ('pending', 'active', 'disabled'))
);
CREATE INDEX IF NOT EXISTS non_channels_provider ON gatewong.channels (provider_id);
CREATE OR REPLACE TRIGGER channels_lastupdate BEFORE UPDATE ON gatewong.channels
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.channels IS '基础信息_上游渠道';
COMMENT ON COLUMN gatewong.channels.id IS '渠道ID';
COMMENT ON COLUMN gatewong.channels.provider_id IS '供应商ID';
COMMENT ON COLUMN gatewong.channels.name IS '渠道名称';
COMMENT ON COLUMN gatewong.channels.protocol IS '上游协议';
COMMENT ON COLUMN gatewong.channels.base_url IS '上游地址';
COMMENT ON COLUMN gatewong.channels.billing_mode IS '计费模式(metered按量/subscription订阅)';
COMMENT ON COLUMN gatewong.channels.secret_ciphertext IS '密钥密文(建渠道后按渠道ID加密回写)';
COMMENT ON COLUMN gatewong.channels.secret_nonce IS '密钥加密随机数';
COMMENT ON COLUMN gatewong.channels.secret_key_version IS '密钥版本号';
COMMENT ON COLUMN gatewong.channels.config_version IS '配置版本号(变更即自增)';
COMMENT ON COLUMN gatewong.channels.probe_generation IS '连通性探测代号(用于丢弃过期探测结果)';
COMMENT ON COLUMN gatewong.channels.verified_version IS '最近一次探测通过的配置版本号';
COMMENT ON COLUMN gatewong.channels.tested_at IS '最近一次探测时间';
COMMENT ON COLUMN gatewong.channels.probe_error IS '最近一次探测错误';
COMMENT ON COLUMN gatewong.channels.status IS '渠道状态(pending待验证/active可用/disabled停用)';
COMMENT ON COLUMN gatewong.channels.ever_activated IS '是否曾经启用(启用过则不可删除)';
COMMENT ON COLUMN gatewong.channels.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.channels.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.channels.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.channels.created_user IS '创建人';
COMMENT ON COLUMN gatewong.channels.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.channels.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.channels.deleted IS '是否删除(否/是)';

-- 渠道模型：渠道下可用的上游模型及其能力声明。
CREATE TABLE IF NOT EXISTS gatewong.channel_models (
    id char(12) NOT NULL DEFAULT ('CM' || lpad(nextval('gatewong.cm')::varchar, 10, '0')),
    channel_id char(12) NOT NULL,
    upstream_model text NOT NULL,
    capabilities jsonb NOT NULL DEFAULT '{}',
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_channel_models PRIMARY KEY (id),
    CONSTRAINT uni_channel_models_channel_upstream UNIQUE (channel_id, upstream_model),
    CONSTRAINT fk_channel_models_channel FOREIGN KEY (channel_id)
        REFERENCES gatewong.channels(id) ON DELETE CASCADE,
    CONSTRAINT chk_channel_models_capabilities CHECK (jsonb_typeof(capabilities) = 'object')
);
CREATE OR REPLACE TRIGGER channel_models_lastupdate BEFORE UPDATE ON gatewong.channel_models
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.channel_models IS '基础信息_渠道模型';
COMMENT ON COLUMN gatewong.channel_models.id IS '渠道模型ID';
COMMENT ON COLUMN gatewong.channel_models.channel_id IS '所属渠道ID';
COMMENT ON COLUMN gatewong.channel_models.upstream_model IS '上游模型名';
COMMENT ON COLUMN gatewong.channel_models.capabilities IS '能力声明(是否支持流式、Token上限等)';
COMMENT ON COLUMN gatewong.channel_models.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.channel_models.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.channel_models.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.channel_models.created_user IS '创建人';
COMMENT ON COLUMN gatewong.channel_models.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.channel_models.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.channel_models.deleted IS '是否删除(否/是)';

-- 模型别名：调用方使用的模型名，指向一组候选渠道模型。
CREATE TABLE IF NOT EXISTS gatewong.aliases (
    id char(12) NOT NULL DEFAULT ('AL' || lpad(nextval('gatewong.al')::varchar, 10, '0')),
    name text NOT NULL,
    current_revision bigint,
    published boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_aliases PRIMARY KEY (id),
    CONSTRAINT uni_aliases_name UNIQUE (name)
);
CREATE OR REPLACE TRIGGER aliases_lastupdate BEFORE UPDATE ON gatewong.aliases
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.aliases IS '基础信息_模型别名';
COMMENT ON COLUMN gatewong.aliases.id IS '模型别名ID';
COMMENT ON COLUMN gatewong.aliases.name IS '模型别名';
COMMENT ON COLUMN gatewong.aliases.current_revision IS '当前发布版本号';
COMMENT ON COLUMN gatewong.aliases.published IS '是否已发布';
COMMENT ON COLUMN gatewong.aliases.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.aliases.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.aliases.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.aliases.created_user IS '创建人';
COMMENT ON COLUMN gatewong.aliases.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.aliases.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.aliases.deleted IS '是否删除(否/是)';

-- 路由：别名与渠道模型的候选关系（草稿态）。
CREATE TABLE IF NOT EXISTS gatewong.routes (
    alias_id char(12) NOT NULL,
    channel_model_id char(12) NOT NULL,
    priority integer NOT NULL,
    weight integer NOT NULL,
    CONSTRAINT pk_routes PRIMARY KEY (alias_id, channel_model_id),
    CONSTRAINT fk_routes_alias FOREIGN KEY (alias_id)
        REFERENCES gatewong.aliases(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_routes_channel_model FOREIGN KEY (channel_model_id)
        REFERENCES gatewong.channel_models(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_routes_priority CHECK (priority >= 0),
    CONSTRAINT chk_routes_weight CHECK (weight > 0)
);
CREATE INDEX IF NOT EXISTS non_routes_channel_model ON gatewong.routes (channel_model_id);

COMMENT ON TABLE gatewong.routes IS '基础信息_别名路由草稿';
COMMENT ON COLUMN gatewong.routes.alias_id IS '模型别名ID';
COMMENT ON COLUMN gatewong.routes.channel_model_id IS '渠道模型ID';
COMMENT ON COLUMN gatewong.routes.priority IS '优先级(数字小者优先)';
COMMENT ON COLUMN gatewong.routes.weight IS '权重(大于零)';

-- 别名发布版本：每次发布留下不可变候选快照。
CREATE TABLE IF NOT EXISTS gatewong.alias_revisions (
    alias_id char(12) NOT NULL,
    revision bigint NOT NULL,
    candidates jsonb NOT NULL,
    published_by char(12) NOT NULL,
    published_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT pk_alias_revisions PRIMARY KEY (alias_id, revision),
    CONSTRAINT fk_alias_revisions_alias FOREIGN KEY (alias_id)
        REFERENCES gatewong.aliases(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_alias_revisions_candidates CHECK (jsonb_typeof(candidates) = 'array')
);

COMMENT ON TABLE gatewong.alias_revisions IS '基础信息_别名发布版本';
COMMENT ON COLUMN gatewong.alias_revisions.alias_id IS '模型别名ID';
COMMENT ON COLUMN gatewong.alias_revisions.revision IS '发布版本号';
COMMENT ON COLUMN gatewong.alias_revisions.candidates IS '候选渠道模型快照';
COMMENT ON COLUMN gatewong.alias_revisions.published_by IS '发布人';
COMMENT ON COLUMN gatewong.alias_revisions.published_at IS '发布时间';

-- 管理操作审计：只追加，记录谁在什么时候改了哪条配置。
CREATE TABLE IF NOT EXISTS gatewong.admin_audit (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    actor_id char(12) NOT NULL,
    action text NOT NULL,
    object_id text NOT NULL,
    details jsonb NOT NULL,
    CONSTRAINT pk_admin_audit PRIMARY KEY (id)
);
CREATE INDEX IF NOT EXISTS non_admin_audit_object ON gatewong.admin_audit (object_id, action);

COMMENT ON TABLE gatewong.admin_audit IS '系统域_管理操作审计';
COMMENT ON COLUMN gatewong.admin_audit.id IS '自增主键';
COMMENT ON COLUMN gatewong.admin_audit.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.admin_audit.actor_id IS '操作人';
COMMENT ON COLUMN gatewong.admin_audit.action IS '操作动作';
COMMENT ON COLUMN gatewong.admin_audit.object_id IS '操作对象ID';
COMMENT ON COLUMN gatewong.admin_audit.details IS '操作结果详情';

CREATE OR REPLACE VIEW gatewong.channel_details AS
SELECT id, provider_id, name, protocol, base_url, billing_mode, config_version, verified_version,
       tested_at, probe_error, status, ever_activated
FROM gatewong.channels;

CREATE OR REPLACE VIEW gatewong.draft_candidates AS
SELECT r.alias_id, r.channel_model_id, r.priority, r.weight, m.upstream_model, m.capabilities,
       c.id AS channel_id, c.status, coalesce(c.verified_version = c.config_version, false) AS verified
FROM gatewong.routes r JOIN gatewong.channel_models m ON m.id = r.channel_model_id
JOIN gatewong.channels c ON c.id = m.channel_id;

CREATE OR REPLACE VIEW gatewong.live_candidates AS
SELECT a.id AS alias_id, a.name, a.current_revision, c.id AS channel_id,
       c.status = 'active' AND coalesce(c.verified_version = c.config_version, false) AS available,
       candidate || jsonb_build_object('base_url', c.base_url, 'protocol', c.protocol,
           'config_version', c.config_version, 'billing_mode', c.billing_mode) AS candidate
FROM gatewong.aliases a JOIN gatewong.alias_revisions rev
    ON rev.alias_id = a.id AND rev.revision = a.current_revision
CROSS JOIN LATERAL jsonb_array_elements(rev.candidates) AS candidate
JOIN gatewong.channels c ON c.id = candidate->>'channel_id'
WHERE a.published;

CREATE OR REPLACE FUNCTION gatewong.refresh_catalog() RETURNS void LANGUAGE sql AS $$
    UPDATE gatewong.snapshot
    SET version = version + 1,
        config = jsonb_set(config, '{aliases}', (
            SELECT coalesce(jsonb_object_agg(name, entry), '{}'::jsonb) FROM (
                SELECT name, jsonb_build_object('id', alias_id, 'revision', current_revision,
                    'candidates', jsonb_agg(candidate ORDER BY
                        (candidate->>'priority')::integer, candidate->>'channel_model_id')) AS entry
                FROM gatewong.live_candidates WHERE available
                GROUP BY name, alias_id, current_revision
            ) AS published
        ))
    WHERE singleton;
    SELECT pg_notify('gatewong_snapshot', '');
$$;

COMMENT ON VIEW gatewong.channel_details IS '渠道详情视图';
COMMENT ON VIEW gatewong.draft_candidates IS '别名路由草稿候选视图';
COMMENT ON VIEW gatewong.live_candidates IS '已发布可用候选视图';
COMMENT ON FUNCTION gatewong.refresh_catalog() IS '重算配置快照并通知监听者';
COMMIT;
