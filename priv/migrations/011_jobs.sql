BEGIN;
ALTER TABLE gatewong.channels ADD COLUMN IF NOT EXISTS probe_until timestamptz;
COMMENT ON COLUMN gatewong.channels.probe_until IS '探测冷却截止时间';

-- 后台任务：按租户与任务键去重，靠租约领取。
CREATE TABLE IF NOT EXISTS gatewong.jobs (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    tenant_id char(12) NOT NULL,
    job_key text NOT NULL,
    kind text NOT NULL,
    channel_id char(12),
    config_version bigint,
    report_day date,
    state text NOT NULL DEFAULT 'queued',
    run_at timestamptz NOT NULL DEFAULT now(),
    lease_until timestamptz,
    lease_token text,
    attempts integer NOT NULL DEFAULT 0,
    last_error text,
    finished_at timestamptz,
    CONSTRAINT pk_jobs PRIMARY KEY (id),
    CONSTRAINT uni_jobs_tenant_job_key UNIQUE (tenant_id, job_key),
    CONSTRAINT fk_jobs_channel FOREIGN KEY (channel_id)
        REFERENCES gatewong.channels(id) ON DELETE RESTRICT ON UPDATE RESTRICT,
    CONSTRAINT chk_jobs_kind CHECK (kind IN ('probe', 'daily')),
    CONSTRAINT chk_jobs_state CHECK (state IN ('queued', 'running', 'done', 'failed')),
    CONSTRAINT chk_jobs_lease CHECK ((state='running') = (lease_token IS NOT NULL AND lease_until IS NOT NULL)),
    CONSTRAINT chk_jobs_payload CHECK (
        (kind='probe' AND channel_id IS NOT NULL AND config_version IS NOT NULL AND report_day IS NULL)
        OR (kind='daily' AND report_day IS NOT NULL AND channel_id IS NULL))
);
CREATE INDEX IF NOT EXISTS non_jobs_report_day ON gatewong.jobs (tenant_id, report_day) WHERE kind = 'daily';
CREATE INDEX IF NOT EXISTS non_jobs_recent ON gatewong.jobs (tenant_id, coalesce(finished_at, run_at) DESC, job_key);
CREATE INDEX IF NOT EXISTS non_jobs_cleanup ON gatewong.jobs (tenant_id, finished_at)
    WHERE kind = 'probe' AND state IN ('done', 'failed');
CREATE INDEX IF NOT EXISTS non_jobs_due ON gatewong.jobs (tenant_id, run_at) WHERE state = 'queued';
CREATE INDEX IF NOT EXISTS non_jobs_expiry ON gatewong.jobs (tenant_id, lease_until) WHERE state = 'running';
CREATE INDEX IF NOT EXISTS non_jobs_failed ON gatewong.jobs (tenant_id, finished_at DESC) WHERE state = 'failed';
CREATE UNIQUE INDEX IF NOT EXISTS uni_jobs_active_probe ON gatewong.jobs (tenant_id, channel_id, config_version)
    WHERE kind = 'probe' AND state IN ('queued', 'running');

COMMENT ON TABLE gatewong.jobs IS '系统域_后台任务';
COMMENT ON COLUMN gatewong.jobs.id IS '自增主键';
COMMENT ON COLUMN gatewong.jobs.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.jobs.tenant_id IS '租户ID';
COMMENT ON COLUMN gatewong.jobs.job_key IS '任务键(租户内唯一)';
COMMENT ON COLUMN gatewong.jobs.kind IS '任务类型(probe探测/daily日报/repair修复)';
COMMENT ON COLUMN gatewong.jobs.channel_id IS '渠道ID(probe专用)';
COMMENT ON COLUMN gatewong.jobs.config_version IS '渠道配置版本号(probe专用)';
COMMENT ON COLUMN gatewong.jobs.report_day IS '报表日期(daily专用)';
COMMENT ON COLUMN gatewong.jobs.state IS '任务状态(queued排队/running执行中/done完成/failed失败)';
COMMENT ON COLUMN gatewong.jobs.run_at IS '计划执行时间';
COMMENT ON COLUMN gatewong.jobs.lease_until IS '租约到期时间';
COMMENT ON COLUMN gatewong.jobs.lease_token IS '租约令牌(执行方持有)';
COMMENT ON COLUMN gatewong.jobs.attempts IS '已尝试次数';
COMMENT ON COLUMN gatewong.jobs.last_error IS '最近一次失败原因';
COMMENT ON COLUMN gatewong.jobs.finished_at IS '结束时间';

-- 日报：按租户与业务日生成的聚合结果。
CREATE TABLE IF NOT EXISTS gatewong.daily_reports (
    id bigint GENERATED ALWAYS AS IDENTITY,
    inserttime timestamptz NOT NULL DEFAULT now(),
    tenant_id char(12) NOT NULL,
    report_day date NOT NULL,
    summary jsonb NOT NULL,
    generated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT pk_daily_reports PRIMARY KEY (id),
    CONSTRAINT uni_daily_reports_tenant_day UNIQUE (tenant_id, report_day)
);

COMMENT ON TABLE gatewong.daily_reports IS '系统域_日报';
COMMENT ON COLUMN gatewong.daily_reports.id IS '自增主键';
COMMENT ON COLUMN gatewong.daily_reports.inserttime IS '写入时间';
COMMENT ON COLUMN gatewong.daily_reports.tenant_id IS '租户ID';
COMMENT ON COLUMN gatewong.daily_reports.report_day IS '报表日期';
COMMENT ON COLUMN gatewong.daily_reports.summary IS '日报汇总内容';
COMMENT ON COLUMN gatewong.daily_reports.generated_at IS '生成时间';

-- Invalidate the original business day on late settlement or correction.
-- Revoking the lease also fences a worker that already read the old totals.
-- The business day comes from the request, so the trigger must not gate on the
-- attempt's own started_at: a retry or orphan repair can finish on a later day
-- than the request it belongs to.
CREATE OR REPLACE FUNCTION gatewong.requeue_report() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    business_day date;
    tenant char(12);
BEGIN
    SELECT (r.started_at AT TIME ZONE 'Asia/Shanghai')::date,k.tenant_id INTO business_day,tenant
    FROM gatewong.requests r JOIN gatewong.api_keys k ON k.id=r.key_id WHERE r.id=NEW.request_id;
    IF business_day < (clock_timestamp() AT TIME ZONE 'Asia/Shanghai')::date THEN
        INSERT INTO gatewong.jobs(tenant_id,job_key,kind,report_day)
        VALUES(tenant,'daily:'||to_char(business_day,'YYYY-MM-DD'),'daily',business_day)
        ON CONFLICT(tenant_id,job_key) DO UPDATE SET state='queued',attempts=0,run_at=now(),
            lease_token=NULL,lease_until=NULL,finished_at=NULL,last_error=NULL;
    END IF;
    RETURN NEW;
END $$;
COMMENT ON FUNCTION gatewong.requeue_report() IS '迟到结算或核对后重排原业务日报';

CREATE OR REPLACE TRIGGER correction_report AFTER INSERT ON gatewong.corrections
    FOR EACH ROW EXECUTE FUNCTION gatewong.requeue_report();
CREATE OR REPLACE TRIGGER late_attempt_report AFTER UPDATE OF finished_at ON gatewong.attempts
    FOR EACH ROW WHEN (OLD.finished_at IS NULL AND NEW.finished_at IS NOT NULL)
    EXECUTE FUNCTION gatewong.requeue_report();
COMMIT;
