DO $$
DECLARE t text;
BEGIN
    IF NOT EXISTS (SELECT FROM current_run WHERE phase='accepted')
    THEN RAISE EXCEPTION 'business acceptance required'; END IF;
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname='gatewong' ORDER BY tablename LOOP
        EXECUTE format('DROP TRIGGER gw_cutover_stop ON gatewong.%I',t);
    END LOOP;
    UPDATE gw_cutover.runs SET phase='released',changed_at=clock_timestamp()
        WHERE target='gatewong'::regnamespace;
    PERFORM pg_notify('gatewong_snapshot','');
END $$;
