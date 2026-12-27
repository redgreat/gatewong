DO $$ BEGIN
    IF EXISTS (SELECT FROM report r FULL JOIN
        (SELECT * FROM gw_cutover.baseline WHERE target='gatewong'::regnamespace) b USING(tbl)
        WHERE (r.rows,r.digest) IS DISTINCT FROM (b.rows,b.digest))
    THEN RAISE EXCEPTION 'cutover baseline mismatch'; END IF;
END $$;
