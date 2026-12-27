-- Frozen reference: 8b2b21b, 001-012, without transaction wrappers.
CREATE SCHEMA IF NOT EXISTS gatewong;
CREATE TABLE IF NOT EXISTS gatewong.snapshot (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    version bigint NOT NULL CHECK (version >= 0),
    config jsonb NOT NULL CHECK (jsonb_typeof(config) = 'object')
);
INSERT INTO gatewong.snapshot (version, config) VALUES (0, '{}')
ON CONFLICT (singleton) DO NOTHING;
CREATE TABLE IF NOT EXISTS gatewong.admin_sessions (
    token_digest bytea PRIMARY KEY CHECK (octet_length(token_digest) = 32),
    user_id char(12) NOT NULL,
    tenant_id char(12) NOT NULL,
    csrf_token text NOT NULL,
    expires_at timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS admin_sessions_expires_at ON gatewong.admin_sessions (expires_at);
CREATE TABLE IF NOT EXISTS gatewong.providers (
    id text PRIMARY KEY,
    name text NOT NULL UNIQUE
);
CREATE TABLE IF NOT EXISTS gatewong.channels (
    id text PRIMARY KEY,
    provider_id text NOT NULL REFERENCES gatewong.providers(id),
    name text NOT NULL,
    protocol text NOT NULL DEFAULT 'openai_compatible' CHECK (protocol = 'openai_compatible'),
    base_url text NOT NULL,
    billing_mode text NOT NULL CHECK (billing_mode IN ('metered', 'subscription')),
    secret_ciphertext bytea NOT NULL,
    secret_nonce bytea NOT NULL CHECK (octet_length(secret_nonce) = 12),
    secret_key_version integer NOT NULL CHECK (secret_key_version > 0),
    config_version bigint NOT NULL DEFAULT 1,
    probe_generation bigint NOT NULL DEFAULT 0,
    verified_version bigint,
    tested_at timestamptz,
    probe_error text,
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'active', 'disabled')),
    ever_activated boolean NOT NULL DEFAULT false,
    UNIQUE (provider_id, name)
);
CREATE TABLE IF NOT EXISTS gatewong.channel_models (
    id text PRIMARY KEY,
    channel_id text NOT NULL REFERENCES gatewong.channels(id) ON DELETE CASCADE,
    upstream_model text NOT NULL,
    capabilities jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(capabilities) = 'object'),
    UNIQUE (channel_id, upstream_model)
);
CREATE TABLE IF NOT EXISTS gatewong.aliases (
    id text PRIMARY KEY,
    name text NOT NULL UNIQUE,
    current_revision bigint,
    published boolean NOT NULL DEFAULT false
);
CREATE TABLE IF NOT EXISTS gatewong.routes (
    alias_id text NOT NULL REFERENCES gatewong.aliases(id),
    channel_model_id text NOT NULL REFERENCES gatewong.channel_models(id),
    priority integer NOT NULL CHECK (priority >= 0),
    weight integer NOT NULL CHECK (weight > 0),
    PRIMARY KEY (alias_id, channel_model_id)
);
CREATE TABLE IF NOT EXISTS gatewong.alias_revisions (
    alias_id text NOT NULL REFERENCES gatewong.aliases(id),
    revision bigint NOT NULL,
    candidates jsonb NOT NULL CHECK (jsonb_typeof(candidates) = 'array'),
    published_by char(12) NOT NULL,
    published_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (alias_id, revision)
);
CREATE TABLE IF NOT EXISTS gatewong.admin_audit (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    actor_id char(12) NOT NULL,
    action text NOT NULL,
    object_id text NOT NULL,
    details jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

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
CREATE TABLE IF NOT EXISTS gatewong.requests (
    id text PRIMARY KEY,
    key_id text NOT NULL REFERENCES gatewong.api_keys(id),
    owner_id char(12) NOT NULL,
    alias_id text NOT NULL,
    revision bigint NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    status text NOT NULL DEFAULT 'running',
    FOREIGN KEY (alias_id, revision) REFERENCES gatewong.alias_revisions(alias_id, revision)
);
CREATE TABLE IF NOT EXISTS gatewong.attempts (
    request_id text REFERENCES gatewong.requests(id),
    seq integer NOT NULL,
    channel_model_id text NOT NULL REFERENCES gatewong.channel_models(id),
    config_version bigint NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    finished_at timestamptz,
    status text NOT NULL DEFAULT 'running',
    first_content_ms bigint,
    usage jsonb,
    PRIMARY KEY (request_id, seq)
);
CREATE INDEX IF NOT EXISTS requests_key_time ON gatewong.requests(key_id, started_at);
CREATE INDEX IF NOT EXISTS attempts_model_time ON gatewong.attempts(channel_model_id, started_at);
CREATE INDEX IF NOT EXISTS attempts_open ON gatewong.attempts(started_at) WHERE finished_at IS NULL;
CREATE TABLE IF NOT EXISTS gatewong.price_policies (
    id text PRIMARY KEY, name text NOT NULL UNIQUE
);
CREATE TABLE IF NOT EXISTS gatewong.price_versions (
    id text PRIMARY KEY,
    policy_id text NOT NULL REFERENCES gatewong.price_policies(id),
    version integer NOT NULL,
    effective_at timestamptz NOT NULL,
    currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    timezone text NOT NULL,
    UNIQUE(policy_id, version), UNIQUE(policy_id, effective_at)
);
CREATE TABLE IF NOT EXISTS gatewong.price_periods (
    version_id text REFERENCES gatewong.price_versions(id),
    day_type text CHECK (day_type IN ('ALL','WORKDAY','WEEKEND')),
    start_min integer CHECK (start_min >= 0),
    end_min integer NOT NULL CHECK (end_min > start_min AND end_min <= 1440),
    rates jsonb NOT NULL,
    PRIMARY KEY(version_id, day_type, start_min)
);
ALTER TABLE gatewong.aliases ADD COLUMN IF NOT EXISTS price_policy_id text REFERENCES gatewong.price_policies(id);
ALTER TABLE gatewong.channel_models ADD COLUMN IF NOT EXISTS price_policy_id text REFERENCES gatewong.price_policies(id);
ALTER TABLE gatewong.attempts
    ADD COLUMN IF NOT EXISTS purchase_price jsonb,
    ADD COLUMN IF NOT EXISTS reference_price jsonb,
    ADD COLUMN IF NOT EXISTS billing_mode text,
    ADD COLUMN IF NOT EXISTS usage_source text;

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

CREATE TABLE IF NOT EXISTS gatewong.cost_entries (
    request_id text NOT NULL, seq integer NOT NULL,
    kind text CHECK (kind IN ('purchase','reference')),
    status text NOT NULL CHECK (status IN ('PRICED','PENDING_REVIEW','NO_USAGE','NO_POLICY','SUBSCRIPTION')),
    version_id text REFERENCES gatewong.price_versions(id),
    currency text, amount numeric(28,8), items jsonb,
    PRIMARY KEY(request_id, seq, kind),
    FOREIGN KEY(request_id,seq) REFERENCES gatewong.attempts(request_id,seq)
);
CREATE UNIQUE INDEX IF NOT EXISTS cost_reference_once ON gatewong.cost_entries(request_id) WHERE kind='reference';
CREATE OR REPLACE VIEW gatewong.cost_details AS
SELECT c.request_id,c.seq,c.kind,c.status,c.version_id,c.currency,c.amount::text AS amount,c.items,
       a.usage,a.usage_source,a.channel_model_id,r.started_at,r.owner_id,r.key_id,r.alias_id,
       CASE WHEN c.kind='purchase' THEN a.purchase_price ELSE a.reference_price END AS price
FROM gatewong.cost_entries c JOIN gatewong.attempts a USING(request_id,seq)
JOIN gatewong.requests r ON r.id=c.request_id;
ALTER TABLE gatewong.attempts ADD COLUMN IF NOT EXISTS failure_reason text;
ALTER TABLE gatewong.requests ADD COLUMN IF NOT EXISTS frozen_prices jsonb;
CREATE TABLE IF NOT EXISTS gatewong.key_limits (
    key_id text PRIMARY KEY REFERENCES gatewong.api_keys(id),
    rpm integer NOT NULL CHECK (rpm >= 0),
    tpm bigint NOT NULL CHECK (tpm >= 0),
    concurrency integer NOT NULL CHECK (concurrency >= 0)
);
CREATE TABLE IF NOT EXISTS gatewong.budget_rules (
    key_id text REFERENCES gatewong.api_keys(id),
    currency text CHECK (currency ~ '^[A-Z]{3}$'),
    mode text NOT NULL CHECK (mode IN ('hard','soft','off')),
    ceiling numeric(28,8) NOT NULL CHECK (ceiling >= 0),
    PRIMARY KEY(key_id,currency)
);
CREATE TABLE IF NOT EXISTS gatewong.budget_buckets (
    key_id text, currency text, period date,
    spent numeric(28,8) NOT NULL DEFAULT 0 CHECK (spent >= 0),
    reserved numeric(28,8) NOT NULL DEFAULT 0 CHECK (reserved >= 0),
    PRIMARY KEY(key_id,currency,period),
    FOREIGN KEY(key_id,currency) REFERENCES gatewong.budget_rules(key_id,currency)
);
CREATE TABLE IF NOT EXISTS gatewong.reservations (
    request_id text, seq integer, key_id text NOT NULL, currency text NOT NULL, period date NOT NULL,
    amount numeric(28,8) NOT NULL CHECK (amount >= 0),
    state text NOT NULL DEFAULT 'held' CHECK (state IN ('held','settled','released','review')),
    PRIMARY KEY(request_id,seq),
    FOREIGN KEY(request_id,seq) REFERENCES gatewong.attempts(request_id,seq),
    FOREIGN KEY(key_id,currency,period) REFERENCES gatewong.budget_buckets(key_id,currency,period)
);
CREATE OR REPLACE VIEW gatewong.budget_status AS
SELECT r.key_id,r.currency,r.mode,r.ceiling::text AS ceiling,d.period,
       coalesce(b.spent,0)::text AS spent, coalesce(b.reserved,0)::text AS reserved,
       coalesce(b.spent,0)+coalesce(b.reserved,0) >= r.ceiling AS at_limit
FROM gatewong.budget_rules r
CROSS JOIN (SELECT date_trunc('month',now() AT TIME ZONE 'Asia/Shanghai')::date AS period) d
LEFT JOIN gatewong.budget_buckets b ON b.key_id=r.key_id AND b.currency=r.currency AND b.period=d.period;
ALTER TABLE gatewong.alias_revisions ADD COLUMN IF NOT EXISTS source_revision bigint;

CREATE TABLE IF NOT EXISTS gatewong.corrections (
    request_id text, seq integer,
    currency text NOT NULL, amount numeric(28,8) NOT NULL CHECK (amount >= 0),
    evidence text NOT NULL, actor_id char(12) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(request_id,seq),
    FOREIGN KEY(request_id,seq) REFERENCES gatewong.attempts(request_id,seq)
);

CREATE OR REPLACE VIEW gatewong.reconciliation AS
SELECT a.request_id,a.seq,a.channel_model_id,a.started_at,a.status AS attempt_status,a.failure_reason,
       k.tenant_id,k.id AS key_id,c.status AS original_status,c.amount::text AS original_amount,
       coalesce(b.currency,c.currency,a.purchase_price->>'currency',x.currency) AS currency,
       b.period,b.state AS reservation_state,b.amount::text AS reservation_amount,
       x.amount::text AS confirmed_amount,x.evidence,x.actor_id,x.created_at AS corrected_at
FROM gatewong.attempts a JOIN gatewong.requests r ON r.id=a.request_id
JOIN gatewong.api_keys k ON k.id=r.key_id
LEFT JOIN gatewong.cost_entries c ON c.request_id=a.request_id AND c.seq=a.seq AND c.kind='purchase'
LEFT JOIN gatewong.reservations b ON b.request_id=a.request_id AND b.seq=a.seq
LEFT JOIN gatewong.corrections x ON x.request_id=a.request_id AND x.seq=a.seq
WHERE x.request_id IS NOT NULL OR
      (a.finished_at IS NULL AND a.started_at < now()-interval '5 minutes') OR
      (a.finished_at IS NOT NULL AND
        (b.state IN ('held','review') OR c.status IN ('PENDING_REVIEW','NO_POLICY') OR
         (c.status='NO_USAGE' AND coalesce(a.failure_reason,'') NOT IN
          ('connection_failed','credentials','http_429','http_400'))));

CREATE OR REPLACE VIEW gatewong.reviewed_costs AS
SELECT d.*,a.status AS attempt_status,a.failure_reason,x.amount::text AS confirmed_amount,
       x.currency AS confirmed_currency
FROM gatewong.cost_details d JOIN gatewong.attempts a USING(request_id,seq)
LEFT JOIN gatewong.corrections x ON x.request_id=d.request_id AND x.seq=d.seq AND d.kind='purchase';
CREATE INDEX IF NOT EXISTS requests_time_id ON gatewong.requests(started_at,id);

-- One row per upstream attempt. Reference pricing never enters procurement totals.
CREATE OR REPLACE VIEW gatewong.operation_attempts AS
SELECT k.tenant_id,r.id AS request_id,r.started_at,r.status,r.owner_id,r.key_id,k.project,
       r.alias_id,l.name AS alias_name,r.revision,a.seq,a.status AS attempt_status,
       a.started_at AS attempt_started_at,a.finished_at,a.failure_reason,a.first_content_ms,
       m.channel_id,h.name AS channel_name,m.upstream_model,a.channel_model_id,a.config_version,
       a.usage_source,a.usage,
       coalesce((a.usage->>'total_tokens')::numeric,
           (a.usage->>'prompt_tokens')::numeric+(a.usage->>'completion_tokens')::numeric) AS tokens,
       c.status AS original_status,c.amount AS original_amount,
       coalesce(v.currency,c.currency,a.purchase_price->>'currency') AS currency,
       CASE WHEN v.confirmed_amount IS NOT NULL THEN 'CORRECTED'
            WHEN v.request_id IS NOT NULL THEN 'PENDING_REVIEW'
            ELSE coalesce(c.status,'RUNNING') END AS cost_status,
       CASE WHEN v.confirmed_amount IS NOT NULL THEN v.confirmed_amount::numeric
            WHEN c.status='PRICED' THEN c.amount END AS confirmed_amount,
       CASE WHEN v.request_id IS NOT NULL AND v.confirmed_amount IS NULL THEN c.amount END AS pending_amount
FROM gatewong.requests r JOIN gatewong.api_keys k ON k.id=r.key_id
JOIN gatewong.aliases l ON l.id=r.alias_id
JOIN gatewong.attempts a ON a.request_id=r.id
JOIN gatewong.channel_models m ON m.id=a.channel_model_id
JOIN gatewong.channels h ON h.id=m.channel_id
LEFT JOIN gatewong.cost_entries c ON c.request_id=a.request_id AND c.seq=a.seq AND c.kind='purchase'
LEFT JOIN gatewong.reconciliation v ON v.request_id=a.request_id AND v.seq=a.seq;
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
ALTER TABLE gatewong.jobs DROP CONSTRAINT IF EXISTS jobs_kind_check,
    DROP CONSTRAINT IF EXISTS jobs_check1, DROP CONSTRAINT IF EXISTS jobs_payload_check;
ALTER TABLE gatewong.jobs ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('probe','daily','repair')),
    ADD CONSTRAINT jobs_payload_check CHECK (
        (kind='probe' AND channel_id IS NOT NULL AND config_version IS NOT NULL AND report_day IS NULL)
        OR (kind='daily' AND report_day IS NOT NULL AND channel_id IS NULL)
        OR (kind='repair' AND channel_id IS NULL AND report_day IS NULL AND config_version IS NULL));

CREATE TABLE IF NOT EXISTS gatewong.statement_lines (
    request_id text, seq integer, channel_id text NOT NULL REFERENCES gatewong.channels(id),
    currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    amount numeric(28,8) NOT NULL CHECK (amount >= 0), evidence text NOT NULL,
    actor_id char(12) NOT NULL, imported_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY(request_id,seq), UNIQUE(channel_id,evidence),
    FOREIGN KEY(request_id,seq) REFERENCES gatewong.attempts(request_id,seq)
);
CREATE INDEX IF NOT EXISTS reservations_unresolved ON gatewong.reservations(request_id,seq)
    WHERE state IN ('held','review');

-- A review with no evidence is intentionally dormant. Only new evidence or
-- a known charge/rejection makes it eligible for another budget adjustment.
CREATE OR REPLACE VIEW gatewong.repair_queue AS
SELECT k.tenant_id,q.request_id,q.seq FROM (
    SELECT request_id,seq FROM gatewong.attempts
    WHERE finished_at IS NULL AND started_at < now()-interval '5 minutes'
    UNION
    SELECT b.request_id,b.seq FROM gatewong.reservations b
    JOIN gatewong.attempts a USING(request_id,seq)
    LEFT JOIN gatewong.cost_entries c ON c.request_id=b.request_id AND c.seq=b.seq AND c.kind='purchase'
    LEFT JOIN gatewong.corrections x ON x.request_id=b.request_id AND x.seq=b.seq
    WHERE b.state IN ('held','review') AND a.finished_at IS NOT NULL AND
      (b.state='held' OR x.amount IS NOT NULL OR c.amount IS NOT NULL OR
       a.failure_reason IN ('connection_failed','credentials','http_400','http_429'))
    UNION
    SELECT s.request_id,s.seq FROM gatewong.statement_lines s
    LEFT JOIN gatewong.corrections x USING(request_id,seq)
    WHERE x.request_id IS NULL
) q JOIN gatewong.requests r ON r.id=q.request_id JOIN gatewong.api_keys k ON k.id=r.key_id;
