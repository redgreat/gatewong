-- Validate new versions with the same Erlang pricing rules used by the catalog.
CREATE TEMP VIEW new_prices AS
SELECT v.id,coalesce(jsonb_agg(p.rates || jsonb_build_object('day_type',p.day_type,
    'start_min',p.start_min,'end_min',p.end_min)) FILTER (WHERE p.version_id IS NOT NULL),'[]') periods
FROM gatewong.price_versions v JOIN new_config m ON m.entity='price_versions' AND m.new_id=v.id
LEFT JOIN gatewong.price_periods p ON p.version_id=v.id GROUP BY v.id;
\copy (SELECT encode(convert_to(periods::text,'UTF8'),'hex') FROM new_prices) TO 'prices.in'
-- Compare existing credentials, re-encrypt new ones under the destination text ID.
CREATE TEMP VIEW channel_input AS
SELECT encode(convert_to(n.id,'UTF8'),'hex') AS source,
    CASE WHEN o.id IS NULL THEN pg_temp.original('channels',n.id)
         ELSE concat_ws(':',CASE WHEN e.rotate THEN 'rotate'
             WHEN e.review IS NOT NULL AND n.config_version>o.config_version THEN 'inspect'
             ELSE 'compare' END,encode(convert_to(o.id,'UTF8'),'hex'),
             encode(o.secret_ciphertext,'hex'),encode(o.secret_nonce,'hex'),o.secret_key_version)
    END AS destination,encode(n.secret_ciphertext,'hex') AS ciphertext,
    encode(n.secret_nonce,'hex') AS nonce,n.secret_key_version
FROM gatewong.channels n LEFT JOIN gw_old.channels o ON o.id=pg_temp.original('channels',n.id)
LEFT JOIN channel_edits e ON e.legacy_id=o.id;
\copy (SELECT * FROM channel_input) TO 'channels.in'
\! escript "$GW_REKEY_SCRIPT" "$GW_REKEY_BEAMS" delta
CREATE TEMP TABLE checked_channels(id text,ciphertext text,nonce text,version integer) ON COMMIT DROP;
\copy checked_channels FROM 'channels.out'
UPDATE checked_channels SET id=convert_from(decode(substr(id,8),'hex'),'UTF8') WHERE id LIKE 'rotate:%';
-- A legacy endpoint-only edit with identical credentials needs no manual decision.
UPDATE channel_edits e SET rotate=true WHERE e.review IS NOT NULL AND EXISTS (
    SELECT FROM checked_channels k WHERE k.version>0 AND k.id=e.legacy_id);
UPDATE channel_edits SET review=NULL WHERE review='legacy_endpoint' AND NOT rotate;
SELECT count(*) AS edited_channels,count(*) FILTER(WHERE rotate) AS rotated_credentials FROM channel_edits;
DO $$ BEGIN
    IF (SELECT count(*) FROM checked_channels)<>(SELECT count(*) FROM gatewong.channels)
       OR (SELECT count(*) FROM checked_channels WHERE version=0)<>(SELECT count(*) FROM gw_old.channels)
          -(SELECT count(*) FROM channel_edits WHERE rotate)
       OR EXISTS (SELECT FROM channel_edits e WHERE rotate AND NOT EXISTS (
           SELECT FROM checked_channels k WHERE k.id=e.legacy_id AND k.version>0))
    THEN RAISE EXCEPTION 'incomplete channel credential comparison'; END IF;
END $$;
DROP VIEW channel_input,new_prices;
