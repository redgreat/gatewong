BEGIN;
CREATE INDEX IF NOT EXISTS non_requests_time_id ON gatewong.requests (started_at, id);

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

COMMENT ON VIEW gatewong.operation_attempts IS '运营_尝试明细视图';
COMMIT;
