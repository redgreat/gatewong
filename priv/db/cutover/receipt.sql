-- Only the new request can serve as proof. A historical completed call is insufficient.
CREATE TEMP TABLE verified AS
SELECT l.name AS alias_name,r.id AS request_id
FROM gatewong.requests r JOIN gatewong.aliases l ON l.id=r.alias_id
JOIN gatewong.attempts a ON r.id=a.request_id AND a.status='completed'
JOIN gatewong.cost_entries c ON c.request_id=r.id AND c.seq=a.seq AND c.kind='purchase'
LEFT JOIN gatewong.reservations b ON b.request_id=r.id AND b.seq=a.seq
WHERE r.id=:'call'::bigint AND r.status='completed' AND l.name=:'model'
  AND NOT EXISTS (SELECT FROM gatewong.legacy_ids WHERE entity='requests' AND new_id=r.id::text)
  AND ((c.status='PRICED' AND c.amount IS NOT NULL AND (b.state='settled' OR
      (b.state IS NULL AND NOT EXISTS (SELECT FROM gatewong.budget_rules br
          WHERE br.key_id=r.key_id AND br.currency=c.currency AND br.mode<>'off'))))
      OR (c.status='SUBSCRIPTION' AND a.billing_mode='subscription' AND b.state IS NULL))
  AND NOT EXISTS (SELECT FROM gatewong.attempts other WHERE other.request_id=r.id AND other.finished_at IS NULL)
  AND EXISTS (SELECT FROM gatewong.cost_entries e WHERE e.request_id=r.id AND e.seq=a.seq AND e.kind='reference')
  AND NOT EXISTS (SELECT FROM gatewong.reservations h WHERE h.request_id=r.id AND h.state IN ('held','review'));
DO $$ BEGIN
    IF (SELECT count(*) FROM verified)<>1 THEN RAISE EXCEPTION 'acceptance settlement failed'; END IF;
END $$;
\if :{?acceptance}
\copy verified TO 'verified.tsv'
\endif
