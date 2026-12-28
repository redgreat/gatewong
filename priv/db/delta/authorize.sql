CREATE TEMP TABLE expected (tbl text PRIMARY KEY, rows bigint NOT NULL, digest text NOT NULL) ON COMMIT DROP;
\copy expected FROM 'expected'
DO $$ BEGIN
    IF EXISTS (SELECT FROM delta_report d FULL JOIN expected e USING(tbl)
        WHERE (d.rows,d.digest) IS DISTINCT FROM (e.rows,e.digest))
    THEN RAISE EXCEPTION 'stale delta report; check again'; END IF;
END $$;
