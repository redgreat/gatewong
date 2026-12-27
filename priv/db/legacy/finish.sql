-- Compare every normalized table before dropping any source object.
DO $$
DECLARE mismatch text;
BEGIN
    SELECT string_agg(tbl,', ' ORDER BY tbl) INTO mismatch
    FROM source_report s FULL JOIN report t USING(tbl)
    WHERE (s.rows,s.digest) IS DISTINCT FROM (t.rows,t.digest);
    IF mismatch IS NOT NULL THEN RAISE EXCEPTION 'migration data mismatch: %',mismatch; END IF;
END $$;
SELECT count(*) AS verified_tables,sum(rows) AS verified_rows FROM report;
