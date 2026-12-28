DO $$ BEGIN
    -- Renaming a schema would leave external views and FKs attached to the old OIDs.
    IF EXISTS (SELECT FROM pg_constraint
        WHERE contype='f' AND connamespace<>'gatewong'::regnamespace
          AND confrelid IN (SELECT oid FROM pg_class WHERE relnamespace='gatewong'::regnamespace))
        OR EXISTS (SELECT FROM pg_depend d JOIN pg_rewrite r ON r.oid=d.objid
            JOIN pg_class v ON v.oid=r.ev_class JOIN pg_class t ON t.oid=d.refobjid
            WHERE d.classid='pg_rewrite'::regclass AND d.refclassid='pg_class'::regclass
              AND t.relnamespace='gatewong'::regnamespace AND v.relnamespace<>t.relnamespace)
    THEN RAISE EXCEPTION 'external view or foreign key depends on legacy tables'; END IF;
    IF EXISTS (SELECT FROM gatewong.requests WHERE status='running')
       OR EXISTS (SELECT FROM gatewong.attempts WHERE finished_at IS NULL)
       OR EXISTS (SELECT FROM gatewong.reservations WHERE state='held')
       OR EXISTS (SELECT FROM gatewong.jobs WHERE state='running')
       OR EXISTS (SELECT FROM gatewong.channels WHERE probe_until>clock_timestamp())
    THEN RAISE EXCEPTION 'drain calls, holds and jobs before cutover'; END IF;
END $$;
