-- Run on both layouts. Validated constraints alone cannot detect rows loaded with triggers off.
DO $$
DECLARE fk record; broken boolean;
BEGIN
    FOR fk IN
        SELECT c.conname,c.conrelid::regclass child,c.confrelid::regclass parent,
            string_agg(format('s.%I IS NOT NULL',a.attname),' AND ') present,
            string_agg(format('s.%I=p.%I',a.attname,b.attname),' AND ') matches
        FROM pg_constraint c
        CROSS JOIN LATERAL unnest(c.conkey,c.confkey) AS k(src,dst)
        JOIN pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=k.src
        JOIN pg_attribute b ON b.attrelid=c.confrelid AND b.attnum=k.dst
        WHERE c.connamespace='gatewong'::regnamespace AND c.contype='f'
        GROUP BY c.oid,c.conname,c.conrelid,c.confrelid
    LOOP
        EXECUTE format('SELECT EXISTS (SELECT FROM %s s WHERE %s AND NOT EXISTS
            (SELECT FROM %s p WHERE %s))',fk.child,fk.present,fk.parent,fk.matches) INTO broken;
        IF broken THEN RAISE EXCEPTION 'orphan foreign key %',fk.conname; END IF;
    END LOOP;

    IF EXISTS (SELECT FROM gatewong.jobs j WHERE channel_id IS NOT NULL
        AND NOT EXISTS (SELECT FROM gatewong.channels c WHERE c.id=j.channel_id)) THEN
        RAISE EXCEPTION 'missing legacy reference in channels (jobs)';
    END IF;
    IF EXISTS (SELECT FROM gatewong.alias_revisions r CROSS JOIN LATERAL jsonb_array_elements(r.candidates) c
        WHERE NOT EXISTS (SELECT FROM gatewong.channel_models m WHERE m.id=c->>'channel_model_id'
            AND m.channel_id=c->>'channel_id')) OR EXISTS (
        SELECT FROM gatewong.aliases a WHERE (published OR current_revision IS NOT NULL)
        AND NOT EXISTS (SELECT FROM gatewong.alias_revisions r WHERE r.alias_id=a.id AND revision=a.current_revision))
        OR EXISTS (SELECT FROM gatewong.alias_revisions r WHERE source_revision IS NOT NULL AND
          (source_revision>=revision OR NOT EXISTS (SELECT FROM gatewong.alias_revisions s
             WHERE s.alias_id=r.alias_id AND s.revision=r.source_revision)))
    THEN RAISE EXCEPTION 'invalid legacy alias revision'; END IF;

    IF EXISTS (SELECT FROM gatewong.requests r CROSS JOIN LATERAL jsonb_each(r.frozen_prices) f
        WHERE NOT EXISTS (SELECT FROM gatewong.channel_models m WHERE m.id=f.key)) THEN
        RAISE EXCEPTION 'unknown frozen channel model';
    END IF;
    IF EXISTS (WITH prices(p) AS (
        SELECT purchase_price FROM gatewong.attempts UNION ALL
        SELECT reference_price FROM gatewong.attempts UNION ALL
        SELECT f.value->'price' FROM gatewong.requests r CROSS JOIN LATERAL jsonb_each(r.frozen_prices) f)
        SELECT FROM prices WHERE p<>'null'::jsonb AND NOT EXISTS (
            SELECT FROM gatewong.price_versions v WHERE v.id=p->>'version_id'
                AND v.policy_id=p->>'policy_id' AND v.currency=p->>'currency'))
    THEN RAISE EXCEPTION 'invalid frozen price version or policy'; END IF;

    IF EXISTS (SELECT FROM gatewong.corrections x JOIN gatewong.attempts a USING(request_id,seq)
        LEFT JOIN gatewong.cost_entries c ON c.request_id=x.request_id AND c.seq=x.seq AND c.kind='purchase'
        WHERE x.currency<>coalesce(c.currency,a.purchase_price->>'currency'))
    THEN RAISE EXCEPTION 'correction currency mismatch'; END IF;
    IF EXISTS (SELECT FROM gatewong.statement_lines l JOIN gatewong.attempts a USING(request_id,seq)
        JOIN gatewong.channel_models m ON a.channel_model_id=m.id WHERE m.channel_id<>l.channel_id)
    THEN RAISE EXCEPTION 'statement channel mismatch'; END IF;
    IF EXISTS (SELECT FROM gatewong.cost_entries c JOIN gatewong.attempts a USING(request_id,seq)
        CROSS JOIN LATERAL (SELECT CASE WHEN c.kind='purchase' THEN a.purchase_price ELSE a.reference_price END p) f
        WHERE (c.status IN ('PRICED','PENDING_REVIEW'))<>(c.amount IS NOT NULL)
          OR c.amount<0 OR (c.amount IS NOT NULL AND c.currency IS NULL)
          OR c.version_id::text IS DISTINCT FROM (f.p->>'version_id')
          OR c.currency IS DISTINCT FROM (f.p->>'currency'))
    THEN RAISE EXCEPTION 'cost entry price or amount mismatch'; END IF;
    IF EXISTS (SELECT FROM gatewong.attempts a WHERE finished_at IS NOT NULL
        AND NOT EXISTS (SELECT FROM gatewong.cost_entries c WHERE c.request_id=a.request_id
            AND c.seq=a.seq AND c.kind='purchase'))
    THEN RAISE EXCEPTION 'finished attempt missing purchase entry'; END IF;
    IF EXISTS (SELECT FROM gatewong.requests r WHERE r.status<>'running'
        AND NOT EXISTS (SELECT FROM gatewong.cost_entries c WHERE c.request_id=r.id AND c.kind='reference'))
    THEN RAISE EXCEPTION 'finished request missing reference entry'; END IF;

    -- Only reserved attempts contribute to buckets. Pending review with an amount
    -- can already be settled. Manual corrections take precedence over purchase.
    IF EXISTS (SELECT FROM gatewong.reservations b JOIN gatewong.requests r ON r.id=b.request_id
        JOIN gatewong.attempts a ON a.request_id=b.request_id AND a.seq=b.seq
        LEFT JOIN gatewong.cost_entries c ON c.request_id=b.request_id AND c.seq=b.seq AND c.kind='purchase'
        LEFT JOIN gatewong.corrections x ON x.request_id=b.request_id AND x.seq=b.seq
        WHERE r.key_id<>b.key_id OR b.period<>date_trunc('month',r.started_at AT TIME ZONE 'Asia/Shanghai')::date
            OR b.currency<>c.currency OR b.currency<>x.currency OR b.currency<>a.purchase_price->>'currency'
            OR (b.state='settled')<>(coalesce(x.amount,c.amount) IS NOT NULL))
    THEN RAISE EXCEPTION 'reservation key, period, currency or settlement mismatch'; END IF;
    IF EXISTS (WITH expected AS (
        SELECT r.key_id,r.currency,r.period,
            sum(r.amount) FILTER (WHERE r.state IN ('held','review')) reserved,
            sum(coalesce(x.amount,c.amount)) FILTER (WHERE r.state='settled') spent
        FROM gatewong.reservations r LEFT JOIN gatewong.corrections x USING(request_id,seq)
        LEFT JOIN gatewong.cost_entries c ON c.request_id=r.request_id AND c.seq=r.seq AND c.kind='purchase'
        GROUP BY r.key_id,r.currency,r.period)
        SELECT FROM gatewong.budget_buckets b LEFT JOIN expected e USING(key_id,currency,period)
        WHERE b.spent<>coalesce(e.spent,0) OR b.reserved<>coalesce(e.reserved,0))
    THEN RAISE EXCEPTION 'budget bucket spent or reserved mismatch'; END IF;
END $$;

SELECT kind,currency,status,count(*) AS entries,sum(amount) AS original_amount
FROM gatewong.cost_entries GROUP BY kind,currency,status ORDER BY kind,currency,status;
SELECT currency,count(*) AS buckets,sum(spent) AS spent,sum(reserved) AS reserved
FROM gatewong.budget_buckets GROUP BY currency ORDER BY currency;
SELECT currency,count(*) AS corrections,sum(amount) AS corrected_total
FROM gatewong.corrections GROUP BY currency ORDER BY currency;

\if :converted
-- A cutover check runs before any new writes. Every converted ID must be accounted for.
DO $$
DECLARE t text; mismatch boolean; expected jsonb;
    entities text[] := ARRAY['providers','channels','channel_models','aliases','api_keys',
                             'price_policies','price_versions','requests'];
BEGIN
    IF EXISTS (SELECT FROM gatewong.legacy_ids WHERE NOT (entity=ANY(entities))) THEN
        RAISE EXCEPTION 'unexpected entity in legacy_ids';
    END IF;
    FOREACH t IN ARRAY entities LOOP
        EXECUTE format('SELECT EXISTS (SELECT FROM gatewong.%I a FULL JOIN
            (SELECT new_id FROM gatewong.legacy_ids WHERE entity=$1) b ON a.id::text=b.new_id
            WHERE a.id IS NULL OR b.new_id IS NULL)',t) INTO mismatch USING t;
        IF mismatch THEN RAISE EXCEPTION 'ID mapping mismatch in %',t; END IF;
    END LOOP;
    SELECT coalesce(jsonb_object_agg(name,entry),'{}') INTO expected FROM (
        SELECT name,jsonb_build_object('id',alias_id,'revision',current_revision,
            'candidates',jsonb_agg(candidate ORDER BY (candidate->>'priority')::integer,
                                   candidate->>'channel_model_id')) entry
        FROM gatewong.live_candidates WHERE available GROUP BY name,alias_id,current_revision
    ) a;
    IF (SELECT config->'aliases' FROM gatewong.snapshot WHERE singleton) IS DISTINCT FROM expected THEN
        RAISE EXCEPTION 'published alias snapshot mismatch';
    END IF;
END $$;
\endif
