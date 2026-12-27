BEGIN;
ALTER TABLE gatewong.channels ADD COLUMN IF NOT EXISTS probe_until timestamptz;

CREATE TABLE IF NOT EXISTS gatewong.jobs (
    tenant_id char(12) NOT NULL, job_key text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('probe','daily')),
    channel_id text, config_version bigint, report_day date,
    state text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued','running','done','failed')),
    run_at timestamptz NOT NULL DEFAULT now(), lease_until timestamptz, lease_token text,
    attempts integer NOT NULL DEFAULT 0, last_error text, finished_at timestamptz,
    PRIMARY KEY(tenant_id,job_key),
    CHECK ((state='running') = (lease_token IS NOT NULL AND lease_until IS NOT NULL)),
    CHECK ((kind='probe' AND channel_id IS NOT NULL AND config_version IS NOT NULL AND report_day IS NULL)
        OR (kind='daily' AND report_day IS NOT NULL AND channel_id IS NULL))
);
CREATE INDEX IF NOT EXISTS jobs_report_day ON gatewong.jobs(tenant_id,report_day) WHERE kind='daily';
CREATE INDEX IF NOT EXISTS jobs_recent ON gatewong.jobs(tenant_id,coalesce(finished_at,run_at) DESC,job_key);
CREATE INDEX IF NOT EXISTS jobs_cleanup ON gatewong.jobs(tenant_id,finished_at)
    WHERE kind='probe' AND state IN ('done','failed');
CREATE INDEX IF NOT EXISTS jobs_due ON gatewong.jobs(tenant_id,run_at) WHERE state='queued';
CREATE INDEX IF NOT EXISTS jobs_expiry ON gatewong.jobs(tenant_id,lease_until) WHERE state='running';
CREATE INDEX IF NOT EXISTS jobs_failed ON gatewong.jobs(tenant_id,finished_at DESC) WHERE state='failed';
CREATE UNIQUE INDEX IF NOT EXISTS jobs_active_probe ON gatewong.jobs(tenant_id,channel_id,config_version)
    WHERE kind='probe' AND state IN ('queued','running');

CREATE TABLE IF NOT EXISTS gatewong.daily_reports (
    tenant_id char(12), report_day date, summary jsonb NOT NULL, generated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(tenant_id,report_day)
);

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
CREATE OR REPLACE TRIGGER correction_report AFTER INSERT ON gatewong.corrections
    FOR EACH ROW EXECUTE FUNCTION gatewong.requeue_report();
CREATE OR REPLACE TRIGGER late_attempt_report AFTER UPDATE OF finished_at ON gatewong.attempts
    FOR EACH ROW WHEN (OLD.finished_at IS NULL AND NEW.finished_at IS NOT NULL)
    EXECUTE FUNCTION gatewong.requeue_report();
COMMIT;
