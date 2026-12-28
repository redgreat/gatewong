CREATE TEMP TABLE config_tables ON COMMIT DROP AS
SELECT tbl FROM report WHERE tbl IN ('providers','channels','channel_models','aliases',
        'alias_revisions','routes','price_policies','price_versions','price_periods','api_keys',
        'key_aliases','key_limits','budget_rules');
SELECT EXISTS (SELECT FROM config_tables JOIN changed USING(tbl)) AS config_pending \gset
\if :config_pending
-- Project configuration separately from large call and billing tables. Use exactly the same ID conversion for comparison and replay.
DO $$
DECLARE t text; ignored text[]; conflict boolean;
BEGIN
    FOR t IN SELECT tbl FROM config_tables LOOP
        EXECUTE format('CREATE TEMP TABLE %I ON COMMIT DROP AS
            SELECT p.* FROM gatewong.%I n CROSS JOIN LATERAL
            jsonb_populate_record(NULL::gw_old.%I,pg_temp.normalize(%L,to_jsonb(n),true)) p',
            'cfg_'||t,t,t,t);
        -- Only fields editable through the catalog may diverge from the frozen checkpoint.
        ignored:=CASE t
            WHEN 'channels' THEN ARRAY['name','base_url','protocol','billing_mode','config_version',
                'probe_generation','verified_version','tested_at','probe_error',
                'status','ever_activated','probe_until','secret_ciphertext','secret_nonce','secret_key_version']
            WHEN 'channel_models' THEN ARRAY['price_policy_id','capabilities']
            WHEN 'aliases' THEN ARRAY['price_policy_id','current_revision','published']
            WHEN 'api_keys' THEN ARRAY['prefix','digest','revoked_at']
            WHEN 'key_limits' THEN ARRAY['rpm','tpm','concurrency']
            WHEN 'budget_rules' THEN ARRAY['mode','ceiling']
        END;
        IF ignored IS NOT NULL THEN
            EXECUTE format('SELECT EXISTS (SELECT to_jsonb(o)-$1 FROM gw_old.%I o
                EXCEPT ALL SELECT to_jsonb(p)-$1 FROM %I p)',t,'cfg_'||t) INTO conflict USING ignored;
            IF conflict THEN RAISE EXCEPTION 'unsupported configuration change: %',t; END IF;
        END IF;
    END LOOP;
    IF EXISTS (SELECT FROM gw_old.api_keys o JOIN cfg_api_keys n USING(id)
        WHERE o.revoked_at IS NOT NULL AND n.revoked_at IS DISTINCT FROM o.revoked_at)
    THEN RAISE EXCEPTION 'revoked key cannot be reactivated'; END IF;
    IF EXISTS (SELECT p.* FROM cfg_price_periods p JOIN gw_old.price_versions v ON v.id=p.version_id
        EXCEPT SELECT * FROM gw_old.price_periods)
    THEN RAISE EXCEPTION 'cannot append periods to a historical price version'; END IF;
    IF EXISTS (SELECT FROM gatewong.price_versions v JOIN new_config m
        ON m.entity='price_versions' AND m.new_id=v.id
        WHERE NOT EXISTS (SELECT FROM pg_timezone_names WHERE name=v.timezone))
    THEN RAISE EXCEPTION 'invalid price timezone'; END IF;
END $$;
\endif
