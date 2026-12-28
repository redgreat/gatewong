-- Exclusive locks are held through COMMIT. Trigger DDL and data changes roll back together.
SELECT format('ALTER TABLE gw_old.%I DISABLE TRIGGER gw_cutover_stop',tablename)
FROM pg_tables WHERE schemaname='gw_old' ORDER BY tablename \gexec
ALTER TABLE gw_old.corrections DISABLE TRIGGER correction_report;

\if :config_pending
-- Parent rows precede revisions, grants and any requests made with the new configuration.
INSERT INTO gw_old.providers SELECT * FROM cfg_providers ON CONFLICT(id) DO NOTHING;
INSERT INTO gw_old.price_policies SELECT * FROM cfg_price_policies ON CONFLICT(id) DO NOTHING;
INSERT INTO gw_old.price_versions SELECT * FROM cfg_price_versions ON CONFLICT(id) DO NOTHING;
INSERT INTO gw_old.price_periods SELECT * FROM cfg_price_periods ON CONFLICT DO NOTHING;
UPDATE cfg_channels c SET secret_ciphertext=decode(k.ciphertext,'hex'),
    secret_nonce=decode(k.nonce,'hex'),secret_key_version=k.version
FROM checked_channels k WHERE k.version>0 AND k.id=c.id;
-- Free names before applying swaps. Intermediate names are invisible outside the transaction.
UPDATE gw_old.channels c SET name='gw_cutover_'||txid_current()||'_'||c.id
FROM cfg_channels n WHERE c.id=n.id AND c.name<>n.name;
UPDATE gw_old.channels c SET name=n.name,base_url=n.base_url,protocol=n.protocol,
    billing_mode=n.billing_mode,config_version=n.config_version,
    secret_ciphertext=coalesce(n.secret_ciphertext,c.secret_ciphertext),
    secret_nonce=coalesce(n.secret_nonce,c.secret_nonce),
    secret_key_version=coalesce(n.secret_key_version,c.secret_key_version),
    probe_generation=n.probe_generation,verified_version=n.verified_version,tested_at=n.tested_at,
    probe_error=n.probe_error,status=n.status,ever_activated=n.ever_activated,probe_until=n.probe_until
FROM cfg_channels n WHERE c.id=n.id AND
    (pg_temp.normalize('channels',to_jsonb(c),false) IS DISTINCT FROM
     pg_temp.normalize('channels',to_jsonb(n),false) OR n.secret_ciphertext IS NOT NULL);
INSERT INTO gw_old.channels SELECT c.* FROM cfg_channels c
WHERE NOT EXISTS (SELECT FROM gw_old.channels o WHERE o.id=c.id);

INSERT INTO gw_old.channel_models AS o SELECT * FROM cfg_channel_models
ON CONFLICT(id) DO UPDATE SET price_policy_id=excluded.price_policy_id,capabilities=excluded.capabilities
WHERE (o.price_policy_id,o.capabilities) IS DISTINCT FROM (excluded.price_policy_id,excluded.capabilities);
INSERT INTO gw_old.aliases AS o SELECT * FROM cfg_aliases
ON CONFLICT(id) DO UPDATE SET price_policy_id=excluded.price_policy_id,
    current_revision=excluded.current_revision,published=excluded.published
WHERE (o.price_policy_id,o.current_revision,o.published) IS DISTINCT FROM
    (excluded.price_policy_id,excluded.current_revision,excluded.published);
INSERT INTO gw_old.alias_revisions SELECT * FROM cfg_alias_revisions ON CONFLICT DO NOTHING;
DELETE FROM gw_old.routes o WHERE NOT EXISTS (SELECT FROM cfg_routes n
    WHERE (n.alias_id,n.channel_model_id)=(o.alias_id,o.channel_model_id));
INSERT INTO gw_old.routes AS o SELECT * FROM cfg_routes
ON CONFLICT(alias_id,channel_model_id) DO UPDATE SET priority=excluded.priority,weight=excluded.weight
WHERE (o.priority,o.weight) IS DISTINCT FROM (excluded.priority,excluded.weight);

-- Apply revocation and grant removal as well as additions. Never union old permissions.
INSERT INTO gw_old.api_keys AS o SELECT * FROM cfg_api_keys
ON CONFLICT(id) DO UPDATE SET prefix=excluded.prefix,digest=excluded.digest,revoked_at=excluded.revoked_at
WHERE (o.prefix,o.digest,o.revoked_at) IS DISTINCT FROM (excluded.prefix,excluded.digest,excluded.revoked_at);
DELETE FROM gw_old.key_aliases o WHERE NOT EXISTS (SELECT FROM cfg_key_aliases n
    WHERE (n.key_id,n.alias_id)=(o.key_id,o.alias_id));
INSERT INTO gw_old.key_aliases SELECT * FROM cfg_key_aliases ON CONFLICT DO NOTHING;
INSERT INTO gw_old.key_limits AS o SELECT * FROM cfg_key_limits
ON CONFLICT(key_id) DO UPDATE SET rpm=excluded.rpm,tpm=excluded.tpm,concurrency=excluded.concurrency
WHERE (o.rpm,o.tpm,o.concurrency) IS DISTINCT FROM (excluded.rpm,excluded.tpm,excluded.concurrency);
INSERT INTO gw_old.budget_rules AS o SELECT * FROM cfg_budget_rules
ON CONFLICT(key_id,currency) DO UPDATE SET mode=excluded.mode,ceiling=excluded.ceiling
WHERE (o.mode,o.ceiling) IS DISTINCT FROM (excluded.mode,excluded.ceiling);

\endif
-- Reuse the same typed projection as P18. Only new primary keys enter immutable tables.
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['requests','attempts','cost_entries','statement_lines','corrections','admin_audit'] LOOP
        IF EXISTS (SELECT FROM changed WHERE tbl=t) THEN
            EXECUTE format('INSERT INTO gw_old.%I OVERRIDING SYSTEM VALUE
                SELECT p.* FROM gatewong.%I n CROSS JOIN LATERAL
                jsonb_populate_record(NULL::gw_old.%I,pg_temp.normalize(%L,to_jsonb(n),true)) p
                ON CONFLICT DO NOTHING',t,t,t,t);
        END IF;
    END LOOP;
END $$;

-- Absolute balances are checked against the purchase/correction ledger first. Never add twice.
INSERT INTO gw_old.budget_buckets AS b
SELECT pg_temp.original('api_keys',key_id),currency,period,spent,reserved FROM gatewong.budget_buckets
ON CONFLICT(key_id,currency,period) DO UPDATE SET spent=excluded.spent,reserved=excluded.reserved
WHERE (b.spent,b.reserved) IS DISTINCT FROM (excluded.spent,excluded.reserved);
INSERT INTO gw_old.reservations AS b
SELECT pg_temp.original('requests',request_id::text),seq,pg_temp.original('api_keys',key_id),
       currency,period,amount,state FROM gatewong.reservations
ON CONFLICT(request_id,seq) DO UPDATE SET state=excluded.state
WHERE b.state='review' AND excluded.state IN ('released','settled');

-- Sessions and scheduled work can expire. Copy only the differences, including removals.
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['admin_sessions','jobs','daily_reports'] LOOP
        IF EXISTS (SELECT FROM changed WHERE tbl=t) THEN
            EXECUTE format('CREATE TEMP TABLE projected ON COMMIT DROP AS
                SELECT p.* FROM gatewong.%I n CROSS JOIN LATERAL
                jsonb_populate_record(NULL::gw_old.%I,pg_temp.normalize(%L,to_jsonb(n),true)) p',t,t,t);
            EXECUTE format('DELETE FROM gw_old.%I o WHERE NOT EXISTS
                (SELECT FROM projected p WHERE to_jsonb(o)=to_jsonb(p))',t);
            EXECUTE format('INSERT INTO gw_old.%I SELECT * FROM projected EXCEPT SELECT * FROM gw_old.%I',t,t);
            DROP TABLE projected;
        END IF;
    END LOOP;
END $$;
-- Rebuild derived aliases only after the legacy function can resolve gatewong again.
UPDATE gw_old.snapshot SET version=s.version-1 FROM gatewong.snapshot s
WHERE EXISTS (SELECT FROM changed WHERE tbl='snapshot');

-- Unlike setval, RESTART is transactional. Do not consume IDs on failed recovery.
DO $$
DECLARE next_id bigint;
BEGIN
    SELECT max(id)+1 INTO next_id FROM gw_old.admin_audit;
    IF next_id>(SELECT last_value+is_called::int FROM gw_old.admin_audit_id_seq) THEN
        EXECUTE format('ALTER SEQUENCE gw_old.admin_audit_id_seq RESTART WITH %s',next_id);
    END IF;
END $$;
ALTER TABLE gw_old.corrections ENABLE TRIGGER correction_report;
SELECT format('ALTER TABLE gw_old.%I ENABLE ALWAYS TRIGGER gw_cutover_stop',tablename)
FROM pg_tables WHERE schemaname='gw_old' ORDER BY tablename \gexec
