DO $$ BEGIN
    IF EXISTS (SELECT FROM changed) OR to_regclass('gw_cutover.recovered') IS NULL THEN
        RAISE EXCEPTION 'recover-delta required before rollback';
    END IF;
    IF NOT EXISTS (SELECT FROM gw_cutover.recovered WHERE target='gatewong'::regnamespace) THEN
        RAISE EXCEPTION 'recover-delta required for this cutover';
    END IF;
END $$;
-- Fence stale sessions and retain the current layout as a quarantined copy.
SELECT format('CREATE TRIGGER gw_cutover_stop BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE
    ON gatewong.%I FOR EACH STATEMENT EXECUTE FUNCTION gw_cutover.stop_write()',tablename)
FROM pg_tables WHERE schemaname='gatewong' ORDER BY tablename \gexec
SELECT format('ALTER TABLE gatewong.%I ENABLE ALWAYS TRIGGER gw_cutover_stop',tablename)
FROM pg_tables WHERE schemaname='gatewong' ORDER BY tablename \gexec
REVOKE USAGE ON SCHEMA gatewong FROM :"runtime";
