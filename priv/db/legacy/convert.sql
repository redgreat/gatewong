-- Do not rewrite arbitrary strings (model names, evidence, external IDs or raw audit payloads).
CREATE FUNCTION pg_temp.price(p jsonb) RETURNS jsonb LANGUAGE sql STABLE STRICT AS $$
    SELECT CASE WHEN p='null'::jsonb THEN p ELSE p || jsonb_strip_nulls(
        jsonb_build_object('version_id',pg_temp.mapped('price_versions',p->>'version_id'),
                           'policy_id',pg_temp.mapped('price_policies',p->>'policy_id'))) END
$$;

INSERT INTO gatewong.admin_sessions SELECT * FROM gw_old.admin_sessions;
INSERT INTO gatewong.providers(id,name)
SELECT pg_temp.mapped('providers',id),name FROM gw_old.providers;
INSERT INTO gatewong.price_policies(id,name)
SELECT pg_temp.mapped('price_policies',id),name FROM gw_old.price_policies;
INSERT INTO gatewong.price_versions(id,policy_id,version,effective_at,currency,timezone)
SELECT pg_temp.mapped('price_versions',id),pg_temp.mapped('price_policies',policy_id),
       version,effective_at,currency,timezone FROM gw_old.price_versions;
INSERT INTO gatewong.price_periods(version_id,day_type,start_min,end_min,rates)
SELECT pg_temp.mapped('price_versions',version_id),day_type,start_min,end_min,rates FROM gw_old.price_periods;

INSERT INTO gatewong.channels(id,provider_id,name,protocol,base_url,billing_mode,
    secret_ciphertext,secret_nonce,secret_key_version,config_version,probe_generation,
    verified_version,tested_at,probe_error,status,ever_activated,probe_until)
SELECT k.id,pg_temp.mapped('providers',provider_id),name,protocol,base_url,billing_mode,
    decode(k.ciphertext,'hex'),decode(k.nonce,'hex'),k.version,config_version,probe_generation,
    verified_version,tested_at,probe_error,status,ever_activated,probe_until
FROM gw_old.channels c JOIN rekeyed k ON k.id=pg_temp.mapped('channels',c.id);
INSERT INTO gatewong.channel_models(id,channel_id,upstream_model,capabilities,price_policy_id)
SELECT pg_temp.mapped('channel_models',id),pg_temp.mapped('channels',channel_id),upstream_model,
    capabilities,pg_temp.mapped('price_policies',price_policy_id) FROM gw_old.channel_models;
INSERT INTO gatewong.aliases(id,name,current_revision,published,price_policy_id)
SELECT pg_temp.mapped('aliases',id),name,current_revision,published,pg_temp.mapped('price_policies',price_policy_id)
FROM gw_old.aliases;
INSERT INTO gatewong.routes(alias_id,channel_model_id,priority,weight)
SELECT pg_temp.mapped('aliases',alias_id),pg_temp.mapped('channel_models',channel_model_id),priority,weight
FROM gw_old.routes;

INSERT INTO gatewong.alias_revisions(alias_id,revision,candidates,published_by,published_at,source_revision)
SELECT pg_temp.mapped('aliases',alias_id),revision,
    (SELECT coalesce(jsonb_agg(item || jsonb_build_object(
        'channel_id',pg_temp.mapped('channels',item->>'channel_id'),
        'channel_model_id',pg_temp.mapped('channel_models',item->>'channel_model_id')) ORDER BY pos),'[]')
     FROM jsonb_array_elements(candidates) WITH ORDINALITY AS a(item,pos)),
    published_by,published_at,source_revision FROM gw_old.alias_revisions;

INSERT INTO gatewong.api_keys(id,tenant_id,owner_id,project,prefix,digest,created_at,expires_at,revoked_at)
SELECT pg_temp.mapped('api_keys',id),tenant_id,owner_id,project,prefix,digest,created_at,expires_at,revoked_at
FROM gw_old.api_keys;
INSERT INTO gatewong.key_aliases(key_id,alias_id)
SELECT pg_temp.mapped('api_keys',key_id),pg_temp.mapped('aliases',alias_id) FROM gw_old.key_aliases;
INSERT INTO gatewong.key_limits(key_id,rpm,tpm,concurrency)
SELECT pg_temp.mapped('api_keys',key_id),rpm,tpm,concurrency FROM gw_old.key_limits;
INSERT INTO gatewong.budget_rules(key_id,currency,mode,ceiling)
SELECT pg_temp.mapped('api_keys',key_id),currency,mode,ceiling FROM gw_old.budget_rules;
INSERT INTO gatewong.budget_buckets(key_id,currency,period,spent,reserved)
SELECT pg_temp.mapped('api_keys',key_id),currency,period,spent,reserved FROM gw_old.budget_buckets;

INSERT INTO gatewong.requests(id,inserttime,key_id,owner_id,alias_id,revision,started_at,status,frozen_prices)
OVERRIDING SYSTEM VALUE
SELECT pg_temp.mapped('requests',id)::bigint,started_at,pg_temp.mapped('api_keys',key_id),owner_id,
    pg_temp.mapped('aliases',alias_id),revision,started_at,status,
    CASE WHEN frozen_prices IS NOT NULL THEN
        (SELECT coalesce(jsonb_object_agg(pg_temp.mapped('channel_models',key),
            CASE WHEN value ? 'price' THEN jsonb_set(value,'{price}',pg_temp.price(value->'price')) ELSE value END),'{}') FROM jsonb_each(frozen_prices))
    END FROM gw_old.requests;
INSERT INTO gatewong.attempts(inserttime,request_id,seq,channel_model_id,config_version,started_at,finished_at,
    status,first_content_ms,usage,purchase_price,reference_price,billing_mode,usage_source,failure_reason,upstream_request_id)
SELECT started_at,pg_temp.mapped('requests',request_id)::bigint,seq,pg_temp.mapped('channel_models',channel_model_id),
    config_version,started_at,finished_at,status,first_content_ms,usage,pg_temp.price(purchase_price),
    pg_temp.price(reference_price),billing_mode,usage_source,failure_reason,
    to_jsonb(a)->>'upstream_request_id' FROM gw_old.attempts a;
INSERT INTO gatewong.cost_entries(request_id,seq,kind,status,version_id,currency,amount,items)
SELECT pg_temp.mapped('requests',request_id)::bigint,seq,kind,status,pg_temp.mapped('price_versions',version_id),
    currency,amount,items FROM gw_old.cost_entries;
INSERT INTO gatewong.reservations(request_id,seq,key_id,currency,period,amount,state)
SELECT pg_temp.mapped('requests',request_id)::bigint,seq,pg_temp.mapped('api_keys',key_id),currency,period,amount,state
FROM gw_old.reservations;
INSERT INTO gatewong.statement_lines(request_id,seq,channel_id,currency,amount,evidence,actor_id,inserttime)
SELECT pg_temp.mapped('requests',request_id)::bigint,seq,pg_temp.mapped('channels',channel_id),
    currency,amount,evidence,actor_id,imported_at FROM gw_old.statement_lines;

-- Replaying historical corrections must not enqueue reports or invalidate leases.
ALTER TABLE gatewong.corrections DISABLE TRIGGER correction_report;
INSERT INTO gatewong.corrections(request_id,seq,currency,amount,evidence,actor_id,inserttime)
SELECT pg_temp.mapped('requests',request_id)::bigint,seq,currency,amount,evidence,actor_id,created_at
FROM gw_old.corrections;
ALTER TABLE gatewong.corrections ENABLE TRIGGER correction_report;
INSERT INTO gatewong.jobs(tenant_id,job_key,kind,channel_id,config_version,report_day,state,run_at,
    lease_until,lease_token,attempts,last_error,finished_at)
SELECT tenant_id,CASE WHEN kind='probe' AND starts_with(job_key,'probe:'||channel_id||':')
    THEN 'probe:'||pg_temp.mapped('channels',channel_id)||substr(job_key,7+length(channel_id)) ELSE job_key END,
    kind,pg_temp.mapped('channels',channel_id),config_version,report_day,state,run_at,lease_until,lease_token,
    attempts,last_error,finished_at FROM gw_old.jobs;
INSERT INTO gatewong.daily_reports(tenant_id,report_day,summary,generated_at)
SELECT tenant_id,report_day,summary,generated_at FROM gw_old.daily_reports;

INSERT INTO gatewong.admin_audit(id,inserttime,actor_id,action,object_id,details) OVERRIDING SYSTEM VALUE
SELECT a.id,created_at,actor_id,action,coalesce(m.new_id,a.object_id),details FROM gw_old.admin_audit a
LEFT JOIN gatewong.legacy_ids m ON m.old_id=a.object_id AND m.entity=pg_temp.audit_entity(action);
SELECT setval('gatewong.admin_audit_id_seq',greatest(last_value,
    coalesce((SELECT max(id) FROM gw_old.admin_audit),1)),is_called OR EXISTS(SELECT FROM gw_old.admin_audit))
FROM gw_old.admin_audit_id_seq;
UPDATE gatewong.snapshot SET version=s.version,config=s.config FROM gw_old.snapshot s;
SELECT gatewong.refresh_catalog();
