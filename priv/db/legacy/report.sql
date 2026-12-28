-- Compare business fields in the original ID space. Never export rows or per-row hashes.
SET LOCAL timezone='UTC';
SET LOCAL datestyle='ISO, YMD';
SET LOCAL bytea_output='hex';
CREATE OR REPLACE FUNCTION pg_temp.original(entity_name text, value text)
RETURNS text LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE old_key text;
BEGIN
    SELECT old_id INTO old_key FROM gatewong.legacy_ids WHERE entity=entity_name AND new_id=value;
    IF NOT FOUND THEN RAISE EXCEPTION 'missing ID mapping for %',entity_name; END IF;
    RETURN old_key;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.normalize(tbl text, obj jsonb, converted boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE STRICT AS $$
DECLARE field text; entity_name text; old_key text;
BEGIN
    IF obj='null'::jsonb THEN RETURN obj; END IF;
    IF tbl='snapshot' THEN
        RETURN jsonb_build_array((obj->>'version')::bigint-converted::int,(obj->'config')-'aliases');
    END IF;
    IF tbl='channels' THEN
        obj:=obj-ARRAY['secret_ciphertext','secret_nonce','secret_key_version'];
    ELSIF tbl='attempts' THEN
        obj:=jsonb_build_object('upstream_request_id',null)||obj;
    END IF;
    IF NOT converted THEN RETURN obj; END IF;

    IF tbl IN ('providers','channels','channel_models','aliases','api_keys','price_policies','price_versions') THEN
        IF obj->>'deleted' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'unexpected deletion in %',tbl; END IF;
        obj:=obj-ARRAY['updated_at','deleted_at','created_user','updated_user','deleted_user','deleted'];
        IF tbl<>'api_keys' THEN obj:=obj-'created_at'; END IF;
    ELSIF tbl IN ('attempts','cost_entries','reservations','corrections','statement_lines','jobs','daily_reports') THEN
        obj:=obj-'id';
    END IF;
    IF tbl IN ('admin_audit','corrections') THEN
        obj:=obj||jsonb_build_object('created_at',obj->'inserttime');
    ELSIF tbl='statement_lines' THEN
        obj:=obj||jsonb_build_object('imported_at',obj->'inserttime');
    END IF;
    obj:=obj-'inserttime';

    IF tbl='admin_audit' THEN
        SELECT old_id INTO old_key FROM gatewong.legacy_ids
            WHERE entity=pg_temp.audit_entity(obj->>'action') AND new_id=obj->>'object_id';
        IF FOUND THEN obj:=jsonb_set(obj,'{object_id}',to_jsonb(old_key)); END IF;
        RETURN obj;
    ELSIF tbl='jobs' AND starts_with(obj->>'job_key','probe:'||(obj->>'channel_id')||':') THEN
        obj:=jsonb_set(obj,'{job_key}',to_jsonb('probe:'||pg_temp.original('channels',obj->>'channel_id')
            ||substr(obj->>'job_key',7+length(obj->>'channel_id'))));
    ELSIF tbl='alias_revisions' THEN
        obj:=jsonb_set(obj,'{candidates}',(SELECT coalesce(jsonb_agg(pg_temp.normalize('candidate',v,true)
            ORDER BY pos),'[]') FROM jsonb_array_elements(obj->'candidates') WITH ORDINALITY t(v,pos)));
    ELSIF tbl='requests' AND obj->'frozen_prices'<>'null'::jsonb THEN
        obj:=jsonb_set(obj,'{frozen_prices}',(SELECT coalesce(jsonb_object_agg(
            pg_temp.original('channel_models',key),pg_temp.normalize('frozen',value,true)),'{}')
            FROM jsonb_each(obj->'frozen_prices')));
    END IF;

    FOR field,entity_name IN SELECT * FROM (VALUES
        ('id',tbl),('provider_id','providers'),('channel_id','channels'),('channel_model_id','channel_models'),
        ('alias_id','aliases'),('key_id','api_keys'),('request_id','requests'),('policy_id','price_policies'),
        ('price_policy_id','price_policies'),('version_id','price_versions')) ids(k,e)
        WHERE obj->>k IS NOT NULL
    LOOP
        obj:=jsonb_set(obj,ARRAY[field],to_jsonb(pg_temp.original(entity_name,obj->>field)));
    END LOOP;
    FOREACH field IN ARRAY ARRAY['purchase_price','reference_price','price'] LOOP
        IF obj ? field THEN obj:=jsonb_set(obj,ARRAY[field],pg_temp.normalize('price',obj->field,true)); END IF;
    END LOOP;
    RETURN obj;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.table_report(ns text, converted boolean)
RETURNS TABLE(tbl text, rows bigint, digest text) LANGUAGE plpgsql AS $$
DECLARE t text;
BEGIN
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname=ns
        AND tablename NOT IN ('schema_migrations','legacy_ids') ORDER BY tablename LOOP
-- Bound intermediate aggregates even for a large ledger. Duplicates participate in the digest.
        RETURN QUERY EXECUTE format($query$
    WITH leaves AS (
        SELECT sha256(convert_to(pg_temp.normalize(%L,to_jsonb(t),%L)::text,'UTF8')) h FROM %I.%I t
    ), numbered AS (
        SELECT h,(row_number() OVER (ORDER BY h)-1)/4096 AS chunk FROM leaves
    ), batches AS (
        SELECT chunk,count(*) n,sha256(string_agg(h,''::bytea ORDER BY h)) h FROM numbered GROUP BY chunk
    )
    SELECT %L::text,coalesce(sum(n),0)::bigint,encode(sha256(coalesce(string_agg(h,''::bytea ORDER BY chunk),''::bytea)),'hex')
    FROM batches
        $query$,t,converted,ns,t,t);
    END LOOP;
END $$;
CREATE TEMP TABLE report ON COMMIT DROP AS SELECT * FROM pg_temp.table_report('gatewong',:'converted');
