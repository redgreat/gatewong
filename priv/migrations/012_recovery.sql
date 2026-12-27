BEGIN;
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

COMMIT;
