-- Quarantine the rejected copy. No DROP CASCADE, no automatic rollback after release.
DO $$
DECLARE t text;
BEGIN
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname='gw_old' ORDER BY tablename LOOP
        EXECUTE format('DROP TRIGGER gw_cutover_stop ON gw_old.%I',t);
    END LOOP;
    UPDATE gw_cutover.runs SET phase='rolled_back',changed_at=clock_timestamp()
        WHERE target='gatewong'::regnamespace;
    EXECUTE format('ALTER SCHEMA gatewong RENAME TO %I','gw_rejected_'||'gatewong'::regnamespace::oid);
    ALTER SCHEMA gw_old RENAME TO gatewong;
    PERFORM pg_notify('gatewong_snapshot','');
END $$;
