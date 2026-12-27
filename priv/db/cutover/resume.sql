-- Never operate by name alone. Both schemas must still be the original objects.
CREATE TEMP TABLE current_run ON COMMIT DROP AS
SELECT * FROM gw_cutover.runs WHERE target='gatewong'::regnamespace AND source='gw_old'::regnamespace;
DO $$
DECLARE t record;
BEGIN
    IF NOT EXISTS (SELECT FROM current_run WHERE phase IN ('frozen','accepted'))
    THEN RAISE EXCEPTION 'no reversible cutover; refusing to discard writes'; END IF;
    FOR t IN SELECT schemaname,tablename FROM pg_tables WHERE schemaname IN ('gw_old','gatewong')
        ORDER BY schemaname,tablename LOOP
        EXECUTE format('LOCK TABLE %I.%I IN SHARE MODE',t.schemaname,t.tablename);
        IF NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid=format('%I.%I',t.schemaname,t.tablename)::regclass
            AND tgfoid='gw_cutover.stop_write()'::regprocedure AND tgname='gw_cutover_stop' AND tgenabled='A')
        THEN RAISE EXCEPTION 'missing write guard on %',t.tablename; END IF;
    END LOOP;
END $$;
SELECT runtime AS runtime_oid FROM current_run \gset
SELECT rolname AS runtime FROM pg_roles WHERE oid=:runtime_oid \gset
