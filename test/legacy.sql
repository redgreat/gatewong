INSERT INTO gatewong.providers VALUES ('provider','test');
INSERT INTO gatewong.channels(id,provider_id,name,base_url,billing_mode,secret_ciphertext,secret_nonce,
    secret_key_version,status,verified_version,ever_activated)
VALUES ('0123456789abcdef0123456789abcdef','provider','legacy','https://example.invalid','metered',
    decode(:'cipher','hex'),decode(:'nonce','hex'),1,'active',1,true);
INSERT INTO gatewong.price_policies VALUES ('policy','test');
INSERT INTO gatewong.price_versions VALUES ('version','policy',1,'2020-01-01','USD','UTC');
INSERT INTO gatewong.price_periods VALUES ('version','ALL',0,1440,'{"input":1}');
INSERT INTO gatewong.channel_models VALUES ('model','0123456789abcdef0123456789abcdef','model','{}','policy');
INSERT INTO gatewong.aliases VALUES ('alias','demo',1,true,'policy');
INSERT INTO gatewong.routes VALUES ('alias','model',0,1);
INSERT INTO gatewong.alias_revisions(alias_id,revision,candidates,published_by)
VALUES ('alias',1,'[{"channel_id":"0123456789abcdef0123456789abcdef","channel_model_id":"model","upstream_model":"model","priority":0,"weight":1}]','EU0000000001');
SELECT gatewong.refresh_catalog();
INSERT INTO gatewong.api_keys(id,tenant_id,owner_id,project,prefix,digest)
VALUES ('key','ET0000000001','EU0000000001','test','gw_test',decode(repeat('01',32),'hex'));
INSERT INTO gatewong.key_aliases VALUES ('key','alias');
INSERT INTO gatewong.key_limits VALUES ('key',2,300,4);
INSERT INTO gatewong.budget_rules VALUES ('key','USD','hard',10);
INSERT INTO gatewong.budget_buckets VALUES ('key','USD','2022-01-01',1.00000001,0.33);
INSERT INTO gatewong.requests VALUES ('req','key','EU0000000001','alias',1,'2022-01-01','completed',
    jsonb_build_object('model',jsonb_build_object('mode','metered','price',gatewong.price_at('policy',now()))));
INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,config_version,started_at,finished_at,
    status,usage,purchase_price,reference_price,billing_mode)
SELECT 'req',n,'model',1,'2022-01-01','2022-01-01',CASE WHEN n=1 THEN 'failed' ELSE 'completed' END,
    '{"input":3}',gatewong.price_at('policy',now()),gatewong.price_at('policy',now()),'metered'
FROM generate_series(1,2) n;
INSERT INTO gatewong.cost_entries VALUES ('req',1,'purchase','NO_USAGE','version','USD',null,null);
INSERT INTO gatewong.cost_entries VALUES ('req',2,'reference','PRICED','version','USD',99,'[]');
INSERT INTO gatewong.cost_entries VALUES ('req',2,'purchase','PRICED','version','USD',1,'[]');
INSERT INTO gatewong.reservations VALUES ('req',1,'key','USD','2022-01-01',0.33,'review');
INSERT INTO gatewong.reservations VALUES ('req',2,'key','USD','2022-01-01',2,'settled');
INSERT INTO gatewong.statement_lines(request_id,seq,channel_id,currency,amount,evidence,actor_id)
VALUES ('req',2,'0123456789abcdef0123456789abcdef','USD',1.00000001,'ref','EU0000000001');
INSERT INTO gatewong.corrections(request_id,seq,currency,amount,evidence,actor_id)
VALUES ('req',2,'USD',1.00000001,'ref','EU0000000001');
INSERT INTO gatewong.jobs(tenant_id,job_key,kind,channel_id,config_version)
VALUES ('ET0000000001','probe:0123456789abcdef0123456789abcdef:1:0','probe','0123456789abcdef0123456789abcdef',1);
INSERT INTO gatewong.daily_reports(tenant_id,report_day,summary) VALUES ('ET0000000001','2022-01-01','{"count":2}');
INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)
VALUES ('EU0000000001','reconcile','req','{"request_id":"req"}');
