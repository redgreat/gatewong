-- Allocate from the destination sequences, never from a source sequence.
DO $$
DECLARE t record;
BEGIN
    FOR t IN SELECT * FROM (VALUES ('providers','pr'),('channels','ch'),('channel_models','cm'),
        ('aliases','al'),('api_keys','ak'),('price_policies','pp'),('price_versions','pv')) v(tbl,prefix)
    LOOP
        EXECUTE format('INSERT INTO gatewong.legacy_ids SELECT %L,id,%L||lpad(nextval(%L)::text,10,''0'')
            FROM gw_old.%I ORDER BY id COLLATE "C"', t.tbl,upper(t.prefix),'gatewong.'||t.prefix,t.tbl);
    END LOOP;
END $$;
INSERT INTO gatewong.legacy_ids
SELECT 'requests',id,nextval('gatewong.requests_id_seq')::text
FROM gw_old.requests ORDER BY started_at,id COLLATE "C";

CREATE FUNCTION pg_temp.mapped(tbl text, old_key text) RETURNS text
LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE result text;
BEGIN
    SELECT new_id INTO STRICT result FROM gatewong.legacy_ids WHERE entity=tbl AND old_id=old_key;
    RETURN result;
EXCEPTION WHEN no_data_found THEN
    RAISE EXCEPTION 'missing legacy reference in %',tbl;
END $$;

CREATE TEMP TABLE rekeyed (id text PRIMARY KEY, ciphertext text, nonce text, version integer) ON COMMIT DROP;
\copy (SELECT encode(convert_to(id,'UTF8'),'hex'),pg_temp.mapped('channels',id),encode(secret_ciphertext,'hex'),encode(secret_nonce,'hex'),secret_key_version FROM gw_old.channels) TO 'channels.in'
\! escript "$GW_REKEY_SCRIPT" "$GW_REKEY_BEAMS"
\copy rekeyed FROM 'channels.out'
