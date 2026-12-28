DO $$ BEGIN
    IF EXISTS (SELECT FROM new_requests n FULL JOIN
        (SELECT request_id,legacy_id FROM gw_cutover.request_ids WHERE target='gatewong'::regnamespace) m
        USING(request_id) WHERE n.legacy_id IS DISTINCT FROM m.legacy_id)
    THEN RAISE EXCEPTION 'recovered request mapping mismatch'; END IF;
END $$;
DO $$ BEGIN
    IF to_regclass('gw_cutover.config_ids') IS NULL THEN
        IF EXISTS (SELECT FROM new_config) THEN RAISE EXCEPTION 'missing config mappings'; END IF;
    ELSIF EXISTS (SELECT FROM new_config n FULL JOIN
        (SELECT entity,new_id,legacy_id FROM gw_cutover.config_ids WHERE target='gatewong'::regnamespace) m
        USING(entity,new_id) WHERE n.old_id IS DISTINCT FROM m.legacy_id)
    THEN RAISE EXCEPTION 'recovered config mapping mismatch'; END IF;
END $$;
