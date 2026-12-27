BEGIN;
-- 密钥限额：每分钟请求数、每分钟Token数与并发上限。
CREATE TABLE IF NOT EXISTS gatewong.key_limits (
    key_id char(12) NOT NULL,
    rpm integer NOT NULL,
    tpm bigint NOT NULL,
    concurrency integer NOT NULL,
    CONSTRAINT pk_key_limits PRIMARY KEY (key_id),
    CONSTRAINT fk_key_limits_key FOREIGN KEY (key_id)
        REFERENCES gatewong.api_keys(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_key_limits_rpm CHECK (rpm >= 0),
    CONSTRAINT chk_key_limits_tpm CHECK (tpm >= 0),
    CONSTRAINT chk_key_limits_concurrency CHECK (concurrency >= 0)
);

COMMENT ON TABLE gatewong.key_limits IS '基础信息_密钥限额';
COMMENT ON COLUMN gatewong.key_limits.key_id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.key_limits.rpm IS '每分钟请求数上限(0为不限)';
COMMENT ON COLUMN gatewong.key_limits.tpm IS '每分钟Token数上限(0为不限)';
COMMENT ON COLUMN gatewong.key_limits.concurrency IS '并发请求数上限(0为不限)';

-- 预算规则：按币种设定的月度额度与拦截方式。
CREATE TABLE IF NOT EXISTS gatewong.budget_rules (
    key_id char(12) NOT NULL,
    currency text NOT NULL,
    mode text NOT NULL,
    ceiling numeric(28,8) NOT NULL,
    CONSTRAINT pk_budget_rules PRIMARY KEY (key_id, currency),
    CONSTRAINT fk_budget_rules_key FOREIGN KEY (key_id)
        REFERENCES gatewong.api_keys(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_budget_rules_currency CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT chk_budget_rules_mode CHECK (mode IN ('hard', 'soft', 'off')),
    CONSTRAINT chk_budget_rules_ceiling CHECK (ceiling >= 0)
);

COMMENT ON TABLE gatewong.budget_rules IS '基础信息_预算规则';
COMMENT ON COLUMN gatewong.budget_rules.key_id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.budget_rules.currency IS '币种';
COMMENT ON COLUMN gatewong.budget_rules.mode IS '拦截方式(hard硬性/soft软性/off关闭)';
COMMENT ON COLUMN gatewong.budget_rules.ceiling IS '月度额度上限';

-- 预算桶：按自然月累积的已用与预留金额。
CREATE TABLE IF NOT EXISTS gatewong.budget_buckets (
    key_id char(12) NOT NULL,
    currency text NOT NULL,
    period date NOT NULL,
    spent numeric(28,8) NOT NULL DEFAULT 0,
    reserved numeric(28,8) NOT NULL DEFAULT 0,
    CONSTRAINT pk_budget_buckets PRIMARY KEY (key_id, currency, period),
    CONSTRAINT fk_budget_buckets_rule FOREIGN KEY (key_id, currency)
        REFERENCES gatewong.budget_rules(key_id, currency) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_budget_buckets_spent CHECK (spent >= 0),
    CONSTRAINT chk_budget_buckets_reserved CHECK (reserved >= 0)
);

COMMENT ON TABLE gatewong.budget_buckets IS '流水_预算桶';
COMMENT ON COLUMN gatewong.budget_buckets.key_id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.budget_buckets.currency IS '币种';
COMMENT ON COLUMN gatewong.budget_buckets.period IS '预算周期(自然月首日)';
COMMENT ON COLUMN gatewong.budget_buckets.spent IS '已用金额';
COMMENT ON COLUMN gatewong.budget_buckets.reserved IS '预留金额';

-- 预留：准入时按预估用量占用的预算，结算时转为已用或释放。
CREATE TABLE IF NOT EXISTS gatewong.reservations (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    request_id bigint NOT NULL,
    seq integer NOT NULL,
    key_id char(12) NOT NULL,
    currency text NOT NULL,
    period date NOT NULL,
    amount numeric(28,8) NOT NULL,
    state text NOT NULL DEFAULT 'held',
    CONSTRAINT pk_reservations PRIMARY KEY (id),
    CONSTRAINT uni_reservations_request_seq UNIQUE (request_id, seq),
    CONSTRAINT fk_reservations_request_seq FOREIGN KEY (request_id, seq)
        REFERENCES gatewong.attempts(request_id, seq) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT fk_reservations_bucket FOREIGN KEY (key_id, currency, period)
        REFERENCES gatewong.budget_buckets(key_id, currency, period) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_reservations_amount CHECK (amount >= 0),
    CONSTRAINT chk_reservations_state CHECK (state IN ('held', 'settled', 'released', 'review'))
);

COMMENT ON TABLE gatewong.reservations IS '流水_预算预留';
COMMENT ON COLUMN gatewong.reservations.id IS '自增主键';
COMMENT ON COLUMN gatewong.reservations.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.reservations.request_id IS '请求ID';
COMMENT ON COLUMN gatewong.reservations.seq IS '尝试序号';
COMMENT ON COLUMN gatewong.reservations.key_id IS '访问密钥ID';
COMMENT ON COLUMN gatewong.reservations.currency IS '币种';
COMMENT ON COLUMN gatewong.reservations.period IS '预算周期';
COMMENT ON COLUMN gatewong.reservations.amount IS '预留金额';
COMMENT ON COLUMN gatewong.reservations.state IS '预留状态(held占用中/settled已结算/released已释放/review待复核)';

CREATE OR REPLACE VIEW gatewong.budget_status AS
SELECT r.key_id,r.currency,r.mode,r.ceiling::text AS ceiling,d.period,
       coalesce(b.spent,0)::text AS spent, coalesce(b.reserved,0)::text AS reserved,
       coalesce(b.spent,0)+coalesce(b.reserved,0) >= r.ceiling AS at_limit
FROM gatewong.budget_rules r
CROSS JOIN (SELECT date_trunc('month',now() AT TIME ZONE 'Asia/Shanghai')::date AS period) d
LEFT JOIN gatewong.budget_buckets b ON b.key_id=r.key_id AND b.currency=r.currency AND b.period=d.period;

COMMENT ON VIEW gatewong.budget_status IS '预算状态视图';
COMMIT;
