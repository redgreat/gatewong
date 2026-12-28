SET LOCAL row_security = off;
-- Bind the recovery to a released pair of schemas, never to a database name alone.
CREATE TEMP TABLE current_run ON COMMIT DROP AS
SELECT * FROM gw_cutover.runs WHERE target='gatewong'::regnamespace AND source='gw_old'::regnamespace
    AND phase='released';
DO $$ BEGIN
    IF NOT EXISTS (SELECT FROM current_run) THEN RAISE EXCEPTION 'released cutover required'; END IF;
END $$;
SELECT runtime AS runtime_oid FROM current_run \gset
SELECT rolname AS runtime FROM pg_roles WHERE oid=:runtime_oid \gset
\if :writing
SELECT format('LOCK TABLE %I.%I IN ACCESS EXCLUSIVE MODE',schemaname,tablename)
FROM pg_tables WHERE schemaname IN ('gatewong','gw_old') ORDER BY schemaname,tablename \gexec
\endif
DO $$ BEGIN
    IF EXISTS (SELECT FROM pg_tables t WHERE schemaname='gw_old' AND NOT EXISTS (
        SELECT FROM pg_trigger g WHERE tgrelid=format('gw_old.%I',t.tablename)::regclass
        AND tgfoid='gw_cutover.stop_write()'::regprocedure AND tgname='gw_cutover_stop'
        AND tgenabled='A' AND tgtype=62))
    THEN RAISE EXCEPTION 'legacy write guard missing or invalid'; END IF;
END $$;
-- Never extend the original migration map: verify-call must still identify post-release calls.
CREATE TEMP TABLE delta_ids (LIKE gatewong.legacy_ids INCLUDING INDEXES) ON COMMIT DROP;
INSERT INTO delta_ids SELECT * FROM gatewong.legacy_ids;
INSERT INTO delta_ids
SELECT 'requests',lpad(to_hex('gatewong'::regnamespace::oid::bigint),16,'0')||lpad(to_hex(r.id),16,'0'),r.id::text
FROM gatewong.requests r WHERE NOT EXISTS (
    SELECT FROM gatewong.legacy_ids m WHERE m.entity='requests' AND m.new_id=r.id::text);
-- Deterministic across check, retry and recovery. The unique indexes reject collisions.
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['providers','channels','channel_models','aliases','api_keys',
                             'price_policies','price_versions'] LOOP
        EXECUTE format($sql$
            INSERT INTO delta_ids
            SELECT $1,left(encode(sha256(convert_to(concat_ws(':',target::text,$1,n.id),'UTF8')),'hex'),32),
                   n.id::text
            FROM gatewong.%I n CROSS JOIN current_run
            WHERE NOT EXISTS (SELECT FROM gatewong.legacy_ids m WHERE m.entity=$1 AND m.new_id=n.id::text)
        $sql$,t) USING t;
    END LOOP;
END $$;
ANALYZE delta_ids;
CREATE TEMP TABLE new_config ON COMMIT DROP AS
SELECT entity,old_id,new_id FROM delta_ids d WHERE entity<>'requests' AND NOT EXISTS (
    SELECT FROM gatewong.legacy_ids m WHERE m.entity=d.entity AND m.new_id=d.new_id);
SELECT entity,count(*) AS post_release_config FROM new_config GROUP BY entity ORDER BY entity;
