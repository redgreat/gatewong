BEGIN;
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
COMMIT;
