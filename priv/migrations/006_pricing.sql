BEGIN;
CREATE SEQUENCE IF NOT EXISTS gatewong.pp;
CREATE SEQUENCE IF NOT EXISTS gatewong.pv;

-- 价格策略：参考价与采购价各自独立的计费策略。
CREATE TABLE IF NOT EXISTS gatewong.price_policies (
    id char(12) NOT NULL DEFAULT ('PP' || lpad(nextval('gatewong.pp')::varchar, 10, '0')),
    name text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_price_policies PRIMARY KEY (id),
    CONSTRAINT uni_price_policies_name UNIQUE (name)
);
CREATE OR REPLACE TRIGGER price_policies_lastupdate BEFORE UPDATE ON gatewong.price_policies
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.price_policies IS '基础信息_价格策略';
COMMENT ON COLUMN gatewong.price_policies.id IS '价格策略ID';
COMMENT ON COLUMN gatewong.price_policies.name IS '价格策略名称';
COMMENT ON COLUMN gatewong.price_policies.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.price_policies.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.price_policies.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.price_policies.created_user IS '创建人';
COMMENT ON COLUMN gatewong.price_policies.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.price_policies.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.price_policies.deleted IS '是否删除(否/是)';

-- 价格版本：策略下按生效时间排序的不可变版本。
CREATE TABLE IF NOT EXISTS gatewong.price_versions (
    id char(12) NOT NULL DEFAULT ('PV' || lpad(nextval('gatewong.pv')::varchar, 10, '0')),
    policy_id char(12) NOT NULL,
    version integer NOT NULL,
    effective_at timestamptz NOT NULL,
    currency text NOT NULL,
    timezone text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT current_timestamp,
    updated_at timestamptz NOT NULL DEFAULT current_timestamp,
    deleted_at timestamptz,
    created_user char(12),
    updated_user char(12),
    deleted_user char(12),
    deleted boolean NOT NULL DEFAULT false,
    CONSTRAINT pk_price_versions PRIMARY KEY (id),
    CONSTRAINT uni_price_versions_policy_version UNIQUE (policy_id, version),
    CONSTRAINT uni_price_versions_policy_effective UNIQUE (policy_id, effective_at),
    CONSTRAINT fk_price_versions_policy FOREIGN KEY (policy_id)
        REFERENCES gatewong.price_policies(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_price_versions_currency CHECK (currency ~ '^[A-Z]{3}$')
);
CREATE OR REPLACE TRIGGER price_versions_lastupdate BEFORE UPDATE ON gatewong.price_versions
    FOR EACH ROW EXECUTE FUNCTION gatewong.lastupdate();

COMMENT ON TABLE gatewong.price_versions IS '基础信息_价格版本';
COMMENT ON COLUMN gatewong.price_versions.id IS '价格版本ID';
COMMENT ON COLUMN gatewong.price_versions.policy_id IS '价格策略ID';
COMMENT ON COLUMN gatewong.price_versions.version IS '策略内版本号';
COMMENT ON COLUMN gatewong.price_versions.effective_at IS '生效时间';
COMMENT ON COLUMN gatewong.price_versions.currency IS '币种';
COMMENT ON COLUMN gatewong.price_versions.timezone IS '计费时区';
COMMENT ON COLUMN gatewong.price_versions.created_at IS '创建时间';
COMMENT ON COLUMN gatewong.price_versions.updated_at IS '更新时间';
COMMENT ON COLUMN gatewong.price_versions.deleted_at IS '删除时间';
COMMENT ON COLUMN gatewong.price_versions.created_user IS '创建人';
COMMENT ON COLUMN gatewong.price_versions.updated_user IS '更新人';
COMMENT ON COLUMN gatewong.price_versions.deleted_user IS '删除人';
COMMENT ON COLUMN gatewong.price_versions.deleted IS '是否删除(否/是)';

-- 价格时段：版本内按日类型和分钟区间给出的费率。
CREATE TABLE IF NOT EXISTS gatewong.price_periods (
    version_id char(12) NOT NULL,
    day_type text NOT NULL,
    start_min integer NOT NULL,
    end_min integer NOT NULL,
    rates jsonb NOT NULL,
    CONSTRAINT pk_price_periods PRIMARY KEY (version_id, day_type, start_min),
    CONSTRAINT fk_price_periods_version FOREIGN KEY (version_id)
        REFERENCES gatewong.price_versions(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_price_periods_day_type CHECK (day_type IN ('ALL', 'WORKDAY', 'WEEKEND')),
    CONSTRAINT chk_price_periods_start_min CHECK (start_min >= 0),
    CONSTRAINT chk_price_periods_end_min CHECK (end_min > start_min AND end_min <= 1440)
);

COMMENT ON TABLE gatewong.price_periods IS '基础信息_价格时段';
COMMENT ON COLUMN gatewong.price_periods.version_id IS '价格版本ID';
COMMENT ON COLUMN gatewong.price_periods.day_type IS '日类型(ALL全部/WORKDAY工作日/WEEKEND周末)';
COMMENT ON COLUMN gatewong.price_periods.start_min IS '起始分钟(从零点算起)';
COMMENT ON COLUMN gatewong.price_periods.end_min IS '结束分钟(不含)';
COMMENT ON COLUMN gatewong.price_periods.rates IS '费率(每百万Token单价等)';

ALTER TABLE gatewong.aliases ADD COLUMN IF NOT EXISTS price_policy_id char(12);
ALTER TABLE gatewong.aliases DROP CONSTRAINT IF EXISTS fk_aliases_price_policy;
ALTER TABLE gatewong.aliases ADD CONSTRAINT fk_aliases_price_policy FOREIGN KEY (price_policy_id)
    REFERENCES gatewong.price_policies(id) ON DELETE RESTRICT ON UPDATE RESTRICT;
COMMENT ON COLUMN gatewong.aliases.price_policy_id IS '参考价策略ID';

ALTER TABLE gatewong.channel_models ADD COLUMN IF NOT EXISTS price_policy_id char(12);
ALTER TABLE gatewong.channel_models DROP CONSTRAINT IF EXISTS fk_channel_models_price_policy;
ALTER TABLE gatewong.channel_models ADD CONSTRAINT fk_channel_models_price_policy FOREIGN KEY (price_policy_id)
    REFERENCES gatewong.price_policies(id) ON DELETE RESTRICT ON UPDATE RESTRICT;
COMMENT ON COLUMN gatewong.channel_models.price_policy_id IS '采购价策略ID';

ALTER TABLE gatewong.attempts
    ADD COLUMN IF NOT EXISTS purchase_price jsonb,
    ADD COLUMN IF NOT EXISTS reference_price jsonb,
    ADD COLUMN IF NOT EXISTS billing_mode text,
    ADD COLUMN IF NOT EXISTS usage_source text;
COMMENT ON COLUMN gatewong.attempts.purchase_price IS '投递时冻结的采购价';
COMMENT ON COLUMN gatewong.attempts.reference_price IS '投递时冻结的参考价';
COMMENT ON COLUMN gatewong.attempts.billing_mode IS '计费模式(metered按量/subscription订阅)';
COMMENT ON COLUMN gatewong.attempts.usage_source IS '用量来源(UPSTREAM上游/MISSING缺失)';

CREATE OR REPLACE FUNCTION gatewong.price_at(policy text, instant timestamptz)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH chosen AS (
        SELECT *, instant AT TIME ZONE timezone AS local_time
        FROM gatewong.price_versions WHERE policy_id=policy AND effective_at <= instant
        ORDER BY effective_at DESC LIMIT 1
    )
    SELECT to_jsonb(p) || jsonb_build_object('currency',v.currency,'timezone',v.timezone,
           'policy_id',v.policy_id,'version',v.version)
    FROM chosen v JOIN gatewong.price_periods p ON p.version_id=v.id
    WHERE p.day_type IN ('ALL', CASE WHEN extract(isodow FROM local_time) < 6 THEN 'WORKDAY' ELSE 'WEEKEND' END)
      AND (extract(hour FROM local_time)*60 + extract(minute FROM local_time)) BETWEEN start_min AND end_min-1
    ORDER BY (day_type='ALL') LIMIT 1
$$;
COMMENT ON FUNCTION gatewong.price_at(text, timestamptz) IS '按时间点取策略命中的费率';

-- 费用条目：每次尝试的采购价与参考价分开记账，不叠加。
CREATE TABLE IF NOT EXISTS gatewong.cost_entries (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    request_id bigint NOT NULL,
    seq integer NOT NULL,
    kind text NOT NULL,
    status text NOT NULL,
    version_id char(12),
    currency text,
    amount numeric(28,8),
    items jsonb,
    CONSTRAINT pk_cost_entries PRIMARY KEY (id),
    CONSTRAINT uni_cost_entries_request_seq_kind UNIQUE (request_id, seq, kind),
    CONSTRAINT fk_cost_entries_request_seq FOREIGN KEY (request_id, seq)
        REFERENCES gatewong.attempts(request_id, seq) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_cost_entries_version FOREIGN KEY (version_id)
        REFERENCES gatewong.price_versions(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_cost_entries_kind CHECK (kind IN ('purchase', 'reference')),
    CONSTRAINT chk_cost_entries_status CHECK (status IN
        ('PRICED', 'PENDING_REVIEW', 'NO_USAGE', 'NO_POLICY', 'SUBSCRIPTION'))
);
CREATE UNIQUE INDEX IF NOT EXISTS uni_cost_entries_reference_once ON gatewong.cost_entries (request_id)
    WHERE kind = 'reference';

COMMENT ON TABLE gatewong.cost_entries IS '流水_费用条目';
COMMENT ON COLUMN gatewong.cost_entries.id IS '自增主键';
COMMENT ON COLUMN gatewong.cost_entries.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.cost_entries.request_id IS '请求ID';
COMMENT ON COLUMN gatewong.cost_entries.seq IS '尝试序号';
COMMENT ON COLUMN gatewong.cost_entries.kind IS '费用类型(purchase采购/reference参考)';
COMMENT ON COLUMN gatewong.cost_entries.status IS '计价状态(PRICED已计价/PENDING_REVIEW待复核/NO_USAGE无用量/NO_POLICY无策略/SUBSCRIPTION订阅)';
COMMENT ON COLUMN gatewong.cost_entries.version_id IS '价格版本ID';
COMMENT ON COLUMN gatewong.cost_entries.currency IS '币种';
COMMENT ON COLUMN gatewong.cost_entries.amount IS '金额';
COMMENT ON COLUMN gatewong.cost_entries.items IS '计价明细';

CREATE OR REPLACE VIEW gatewong.cost_details AS
SELECT c.request_id,c.seq,c.kind,c.status,c.version_id,c.currency,c.amount::text AS amount,c.items,
       a.usage,a.usage_source,a.channel_model_id,r.started_at,r.owner_id,r.key_id,r.alias_id,
       CASE WHEN c.kind='purchase' THEN a.purchase_price ELSE a.reference_price END AS price
FROM gatewong.cost_entries c JOIN gatewong.attempts a USING(request_id,seq)
JOIN gatewong.requests r ON r.id=c.request_id;

COMMENT ON VIEW gatewong.cost_details IS '费用明细视图';
COMMIT;
