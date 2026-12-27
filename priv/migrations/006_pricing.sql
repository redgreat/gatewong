BEGIN;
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
COMMIT;
