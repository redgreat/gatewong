CREATE TEMP TABLE previous ON COMMIT DROP AS SELECT * FROM pg_temp.table_report('gw_old',false);
CREATE TEMP TABLE checkpoint(tbl text PRIMARY KEY, rows bigint NOT NULL, digest text NOT NULL) ON COMMIT DROP;
DO $$
DECLARE conflict text;
BEGIN
    IF to_regclass('gw_cutover.recovered') IS NOT NULL THEN
        INSERT INTO checkpoint SELECT tbl,rows,digest FROM gw_cutover.recovered WHERE target='gatewong'::regnamespace;
    END IF;
    IF NOT EXISTS (SELECT FROM checkpoint) THEN
        INSERT INTO checkpoint SELECT tbl,rows,digest FROM gw_cutover.baseline WHERE target='gatewong'::regnamespace;
    END IF;
    SELECT string_agg(tbl,', ' ORDER BY tbl) INTO conflict
    FROM previous p FULL JOIN checkpoint b USING(tbl)
    WHERE (p.rows,p.digest) IS DISTINCT FROM (b.rows,b.digest);
    IF conflict IS NOT NULL THEN RAISE EXCEPTION 'frozen legacy data changed: %',conflict; END IF;
END $$;
CREATE TEMP TABLE changed ON COMMIT DROP AS
SELECT tbl,p.rows old_rows,r.rows live_rows FROM report r FULL JOIN previous p USING(tbl)
WHERE (p.rows,p.digest) IS DISTINCT FROM (r.rows,r.digest);
SELECT * FROM changed ORDER BY tbl;
CREATE TEMP TABLE new_requests ON COMMIT DROP AS
SELECT d.new_id::bigint AS request_id,d.old_id AS legacy_id
FROM delta_ids d WHERE d.entity='requests' AND NOT EXISTS (
    SELECT FROM gatewong.legacy_ids m WHERE m.entity='requests' AND m.new_id=d.new_id);
SELECT count(*) AS post_release_requests,count(*) FILTER (WHERE o.id IS NULL) AS not_recovered
FROM new_requests r LEFT JOIN gw_old.requests o ON o.id=r.legacy_id;
DO $$
DECLARE conflict text; t text; diverged boolean;
BEGIN
    SELECT string_agg(tbl,', ' ORDER BY tbl) INTO conflict FROM changed
    WHERE tbl NOT IN ('requests','attempts','cost_entries','corrections','statement_lines',
        'budget_buckets','reservations','admin_audit','admin_sessions','jobs','daily_reports','channels','snapshot',
        'providers','price_policies','price_versions','price_periods','channel_models','aliases','routes',
        'alias_revisions','api_keys','key_aliases','key_limits','budget_rules');
    IF conflict IS NOT NULL THEN RAISE EXCEPTION 'unsupported configuration change: %',conflict; END IF;
    IF EXISTS (SELECT FROM new_requests n
        JOIN gatewong.requests r ON r.id=n.request_id JOIN gatewong.attempts a USING(request_id)
        JOIN gatewong.budget_rules b ON b.key_id=r.key_id AND b.currency=a.purchase_price->>'currency'
        WHERE b.mode<>'off' AND a.billing_mode<>'subscription' AND NOT EXISTS (
            SELECT FROM gatewong.reservations h WHERE h.request_id=a.request_id AND h.seq=a.seq))
    THEN RAISE EXCEPTION 'missing post-release budget reservation'; END IF;
    -- New rows may be appended. Never overwrite or discard a previously recovered ledger row.
    FOR t IN SELECT tbl FROM changed WHERE tbl IN
        ('requests','attempts','cost_entries','corrections','statement_lines','admin_audit',
         'providers','price_policies','price_versions','price_periods','alias_revisions') LOOP
        EXECUTE format('SELECT EXISTS (
            SELECT pg_temp.normalize(%L,to_jsonb(o),false) FROM gw_old.%I o EXCEPT ALL
            SELECT pg_temp.normalize(%L,to_jsonb(n),true) FROM gatewong.%I n)',t,t,t,t) INTO diverged;
        IF diverged THEN RAISE EXCEPTION 'immutable history conflict in %',t; END IF;
    END LOOP;
END $$;
-- The report is tied to this exact cutover. An old report cannot authorize a later run.
CREATE TEMP TABLE delta_report ON COMMIT DROP AS
SELECT * FROM report UNION ALL
SELECT '@cutover',target::bigint,source::text FROM current_run UNION ALL
-- New credentials have no old counterpart during approval. Bind their encrypted input too.
SELECT '@credentials',count(*),encode(sha256(coalesce(string_agg(sha256(convert_to(
    jsonb_build_array(id,secret_key_version,secret_nonce,secret_ciphertext)::text,'UTF8')),
    ''::bytea ORDER BY id),''::bytea)),'hex') FROM gatewong.channels;
SELECT EXISTS(SELECT FROM changed) AS pending \gset
