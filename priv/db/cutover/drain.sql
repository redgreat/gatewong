-- Called after acquiring the migration lock and exclusive locks on every source table.
SELECT :'runtime'::regrole::oid AS runtime_oid \gset
DO $$
BEGIN
    IF to_regnamespace('gw_old') IS NOT NULL THEN RAISE EXCEPTION 'rollback schema already exists'; END IF;
END $$;
CREATE TEMP TABLE expected (tbl text PRIMARY KEY, rows bigint NOT NULL, digest text NOT NULL) ON COMMIT DROP;
\copy expected FROM 'expected'
DO $$ BEGIN
    IF EXISTS (SELECT FROM report r FULL JOIN expected e USING(tbl)
        WHERE (r.rows,r.digest) IS DISTINCT FROM (e.rows,e.digest))
    THEN RAISE EXCEPTION 'source changed since preflight'; END IF;
END $$;
