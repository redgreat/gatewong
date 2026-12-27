-- Called after acquiring the migration lock and exclusive locks on every source table.
SELECT :'runtime'::regrole::oid AS runtime_oid \gset
DO $$
BEGIN
    IF to_regnamespace('gw_old') IS NOT NULL THEN RAISE EXCEPTION 'rollback schema already exists'; END IF;
    IF EXISTS (SELECT FROM gatewong.requests WHERE status='running')
       OR EXISTS (SELECT FROM gatewong.attempts WHERE finished_at IS NULL)
       OR EXISTS (SELECT FROM gatewong.reservations WHERE state='held')
       OR EXISTS (SELECT FROM gatewong.jobs WHERE state='running')
       OR EXISTS (SELECT FROM gatewong.channels WHERE probe_until>clock_timestamp())
    THEN RAISE EXCEPTION 'drain calls, holds and jobs before cutover'; END IF;
END $$;
CREATE TEMP TABLE expected (tbl text PRIMARY KEY, rows bigint NOT NULL, digest text NOT NULL) ON COMMIT DROP;
\copy expected FROM 'expected'
DO $$ BEGIN
    IF EXISTS (SELECT FROM report r FULL JOIN expected e USING(tbl)
        WHERE (r.rows,r.digest) IS DISTINCT FROM (e.rows,e.digest))
    THEN RAISE EXCEPTION 'source changed since preflight'; END IF;
END $$;
