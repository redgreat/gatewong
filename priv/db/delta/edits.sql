-- Match the catalog's edit semantics. Probe/activation fields are independent of the edit chain.
CREATE FUNCTION pg_temp.edit_fields(j jsonb) RETURNS jsonb LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT jsonb_object_agg(key,value) FROM jsonb_each(j)
    WHERE key IN ('id','provider_id','name','base_url','protocol','billing_mode','config_version')
$$;
CREATE FUNCTION pg_temp.valid_edit(j jsonb, origin jsonb) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(j->'id'=origin->'id' AND j->'provider_id'=origin->'provider_id'
        AND jsonb_typeof(j->'name')='string' AND jsonb_typeof(j->'base_url')='string'
        AND j->>'protocol' IN ('openai_compatible','openai_responses','anthropic_messages','gemini')
        AND j->>'billing_mode' IN ('metered','subscription')
        AND jsonb_typeof(j->'config_version')='number' AND j->>'config_version' ~ '^[1-9][0-9]*$',false)
$$;
CREATE TEMP TABLE prior_seals(legacy_id text PRIMARY KEY, frozen bytea, live bytea) ON COMMIT DROP;
CREATE TEMP TABLE channel_edits(legacy_id text PRIMARY KEY, edits integer, rotate boolean, review text, scope jsonb) ON COMMIT DROP;
DO $$
DECLARE
    c record; a jsonb; prev jsonb; next_fields jsonb; edits integer;
    event record; before_fields jsonb; prior_version bigint; last_change bigint;
    conflicts jsonb; fault text; observed bigint;
    gaps jsonb; legacy_steps integer; endpoint_edits integer; rotations integer;
    reason text; rotated boolean; endpoint_changed boolean; digest text; expected_version bigint;
BEGIN
    -- P19-P21 releases have no fingerprint checkpoint until their first P22 recovery.
    IF to_regclass('gw_cutover.channel_seals') IS NOT NULL THEN
        INSERT INTO prior_seals SELECT legacy_id,frozen,live FROM gw_cutover.channel_seals
        WHERE target='gatewong'::regnamespace;
    END IF;
    IF EXISTS (SELECT FROM prior_seals) AND EXISTS (
        SELECT FROM prior_seals s FULL JOIN gw_old.channels o ON s.legacy_id=o.id
        WHERE s.frozen IS DISTINCT FROM sha256(o.secret_ciphertext||o.secret_nonce||int4send(o.secret_key_version)))
    THEN RAISE EXCEPTION 'frozen channel credential conflict'; END IF;

    CREATE TEMP TABLE recent_channel_audit ON COMMIT DROP AS
        SELECT id,action,object_id,details FROM gatewong.admin_audit u
        WHERE action IN ('edit_channel','activate_channel','disable_channel','test_channel')
            AND NOT EXISTS (SELECT FROM gw_old.admin_audit b WHERE b.id=u.id);
    CREATE INDEX ON recent_channel_audit(object_id,id);
    FOR c IN SELECT n.id,o.id AS legacy_id,n.config_version,n.verified_version,n.status,o.status AS old_status,
        n.probe_generation,o.probe_generation AS old_generation,o.config_version AS old_version,
        o.ever_activated AND NOT n.ever_activated AS lost_history,
        pg_temp.edit_fields(to_jsonb(o)||jsonb_build_object('id',n.id,'provider_id',n.provider_id)) AS original,
        pg_temp.edit_fields(to_jsonb(n)) AS current_fields,
        encode(sha256(n.secret_ciphertext||n.secret_nonce||int4send(n.secret_key_version)),'hex') AS current_digest,
        encode(s.live,'hex') AS prior_digest
        FROM gatewong.channels n JOIN gw_old.channels o ON o.id=pg_temp.original('channels',n.id)
        LEFT JOIN prior_seals s ON s.legacy_id=o.id
    LOOP
        prev:=c.original;
        edits:=0;
        reason:=NULL;
        rotated:=false;
        digest:=c.prior_digest;
        conflicts:='[]';
        gaps:='[]';
        IF c.config_version<c.old_version OR (c.config_version=c.old_version AND
            (c.original->'base_url',c.original->'protocol') IS DISTINCT FROM
            (c.current_fields->'base_url',c.current_fields->'protocol'))
        THEN RAISE EXCEPTION 'unsupported configuration change: channels (%)',c.id; END IF;
        legacy_steps:=0;
        endpoint_edits:=0;
        rotations:=0;
        last_change:=NULL;
        FOR event IN SELECT id,details FROM recent_channel_audit
            WHERE action='edit_channel' AND object_id=c.id::text ORDER BY id
        LOOP
            a:=event.details;
            before_fields:=pg_temp.edit_fields(a->'previous');
            next_fields:=pg_temp.edit_fields(a);
            -- Only a forward gap between intact records is reviewable. Never repair an
            -- internally inconsistent event by treating it as a series of missing edits.
            IF NOT pg_temp.valid_edit(before_fields,c.original)
               OR NOT pg_temp.valid_edit(next_fields,c.original)
            THEN RAISE EXCEPTION 'channel edit history conflict: %',c.id; END IF;
            prior_version:=(prev->>'config_version')::bigint;
            expected_version:=(before_fields->>'config_version')::bigint;
            observed:=(next_fields->>'config_version')::bigint;
            fault:=CASE
                WHEN expected_version<prior_version OR observed<expected_version THEN 'version_regression'
                WHEN expected_version>c.config_version OR observed>c.config_version THEN 'outside_range'
                WHEN expected_version=prior_version AND before_fields<>prev THEN 'same_version_conflict'
            END;
            IF fault IS NOT NULL THEN
                conflicts:=conflicts||jsonb_build_object('id',event.id,'kind',fault,
                    'prior',prior_version,'before',expected_version,'after',observed);
            ELSIF expected_version>prior_version THEN
                gaps:=gaps||jsonb_build_array(jsonb_build_array(prior_version+1,expected_version));
                digest:=NULL;
            END IF;
            endpoint_changed:=(next_fields->'base_url',next_fields->'protocol')
                IS DISTINCT FROM (before_fields->'base_url',before_fields->'protocol');
            IF endpoint_changed THEN endpoint_edits:=endpoint_edits+1; END IF;
            IF a->>'rotation_digest' IS NOT NULL THEN
                digest:=a->>'rotation_digest';
                IF digest !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid rotation digest: %',c.id; END IF;
                rotations:=rotations+1;
                rotated:=true;
                expected_version:=expected_version+1;
            ELSIF NOT (a ? 'rotation_digest') AND NOT endpoint_changed
                AND (next_fields->>'config_version')::bigint=expected_version+1 THEN
                -- Before P22 only a secret edit could advance the version at a fixed endpoint.
                legacy_steps:=legacy_steps+1;
                digest:=NULL;
                rotations:=rotations+1;
                rotated:=true;
                expected_version:=expected_version+1;
            ELSIF endpoint_changed THEN
                IF NOT (a ? 'rotation_digest') THEN
                    legacy_steps:=legacy_steps+1;
                    reason:='legacy_endpoint';
                    digest:=NULL;
                END IF;
                expected_version:=expected_version+1;
            END IF;
            IF observed<>expected_version AND fault IS NULL THEN
                fault:=CASE WHEN observed=(before_fields->>'config_version')::bigint
                    THEN 'same_version_conflict' ELSE 'invalid_transition' END;
                conflicts:=conflicts||jsonb_build_object('id',event.id,'kind',fault,
                    'before',before_fields->'config_version','after',observed,'expected',expected_version);
            END IF;
            IF expected_version>(before_fields->>'config_version')::bigint THEN last_change:=event.id; END IF;
            prev:=next_fields;
            edits:=edits+1;
        END LOOP;
        prior_version:=(prev->>'config_version')::bigint;
        IF c.config_version>prior_version THEN
            gaps:=gaps||jsonb_build_array(jsonb_build_array(prior_version+1,c.config_version));
            digest:=NULL;
        ELSIF prev IS DISTINCT FROM c.current_fields THEN
            IF edits<>0 THEN
                conflicts:=conflicts||jsonb_build_object('kind',
                    CASE WHEN c.config_version<prior_version THEN 'version_regression'
                         ELSE 'same_version_conflict' END,'prior',prior_version,'live',c.config_version);
            ELSE
                reason:='missing_edit';
            END IF;
        END IF;
        IF conflicts<>'[]' THEN
            reason:='audit_conflict';
        ELSIF gaps<>'[]' THEN
            reason:=CASE WHEN edits=0 AND c.config_version=c.old_version+1
                         THEN 'missing_edit' ELSE 'version_gap' END;
        ELSIF legacy_steps>1 THEN
            -- Endpoints or secrets can return to their original values after several edits.
            reason:='legacy_chain';
        END IF;
        IF digest IS NOT NULL AND digest IS DISTINCT FROM c.current_digest
        THEN RAISE EXCEPTION 'channel credential conflict: %',c.id; END IF;
        IF c.lost_history OR c.probe_generation<c.old_generation
           OR (c.status='active' AND c.verified_version IS DISTINCT FROM c.config_version)
           OR (c.verified_version IS NOT NULL AND (c.verified_version<>c.config_version OR
               (c.config_version>c.old_version AND c.probe_generation=c.old_generation)))
        THEN RAISE EXCEPTION 'channel verification conflict: %',c.id; END IF;
        -- Only the final endpoint is restored. Require its own probe and activation,
        -- even when all intervening edit records are unavailable.
        IF c.verified_version IS NOT NULL AND c.config_version>c.old_version THEN
            SELECT id,details INTO event FROM recent_channel_audit
            WHERE object_id=c.id::text AND action='test_channel' ORDER BY id DESC LIMIT 1;
            IF NOT FOUND OR event.id<=last_change OR event.details->'ok' IS DISTINCT FROM 'true'::jsonb
               OR event.details->'channel'->>'verified_version' IS DISTINCT FROM c.config_version::text
               OR (pg_temp.edit_fields(event.details->'channel')-ARRAY['name','billing_mode'])
                  IS DISTINCT FROM (c.current_fields-ARRAY['name','billing_mode'])
            THEN RAISE EXCEPTION 'missing channel probe: %',c.id; END IF;
        END IF;
        IF c.status='active' AND (c.old_status<>'active' OR c.config_version>c.old_version) AND
            (SELECT action='activate_channel' AND details->>'config_version'=c.config_version::text
                 AND (last_change IS NULL OR id>last_change)
                 AND (pg_temp.edit_fields(details)-ARRAY['name','billing_mode'])=
                     (c.current_fields-ARRAY['name','billing_mode'])
             FROM recent_channel_audit WHERE object_id=c.id::text AND action IN ('activate_channel','disable_channel')
             ORDER BY id DESC LIMIT 1) IS NOT TRUE
        THEN RAISE EXCEPTION 'missing channel activation: %',c.id; END IF;
        IF edits>0 OR reason IS NOT NULL THEN
            INSERT INTO channel_edits VALUES(c.legacy_id,edits,rotated,reason,
                jsonb_build_object('from',c.old_version,'to',c.config_version,'gaps',gaps,
                    'edits',edits,'endpoint_edits',endpoint_edits,'known_rotations',rotations,
                    'legacy_steps',legacy_steps) || CASE WHEN conflicts='[]' THEN '{}'::jsonb
                        ELSE jsonb_build_object('conflicts',conflicts) END);
        END IF;
    END LOOP;
END $$;
