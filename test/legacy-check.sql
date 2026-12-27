DO $$
BEGIN
    IF (SELECT count(*) FROM gatewong.legacy_ids)<>8 OR
       (SELECT count(*) FROM gatewong.operation_attempts)<>2 OR
       NOT EXISTS (SELECT FROM gatewong.operation_attempts WHERE seq=2 AND cost_status='CORRECTED'
                   AND confirmed_amount=1.00000001 AND original_amount=1) OR
       NOT EXISTS (SELECT FROM gatewong.requests r JOIN gatewong.attempts a ON a.request_id=r.id
            JOIN gatewong.cost_entries c USING(request_id,seq)
            JOIN gatewong.reservations b USING(request_id,seq)
            JOIN gatewong.statement_lines s USING(request_id,seq)
            JOIN gatewong.channel_models m ON m.id=a.channel_model_id AND m.channel_id=s.channel_id
            JOIN gatewong.key_aliases k ON k.alias_id=r.alias_id AND k.key_id=r.key_id
            JOIN gatewong.budget_buckets d ON d.key_id=b.key_id AND b.period=d.period
            WHERE r.frozen_prices->m.id->'price'=a.purchase_price AND a.reference_price=a.purchase_price
              AND a.purchase_price->>'version_id'=c.version_id AND a.purchase_price->>'policy_id'=m.price_policy_id
              AND b.key_id=r.key_id AND b.state='settled' AND d.spent=s.amount AND d.reserved=0.33) OR
       NOT EXISTS (SELECT FROM gatewong.snapshot WHERE version=2
            AND config#>>'{aliases,demo,candidates,0,channel_id}'='CH0000000001'
            AND config#>>'{aliases,demo,candidates,0,channel_model_id}'='CM0000000001'
            AND config#>>'{aliases,demo,candidates,0,upstream_model}'='model') OR
       NOT EXISTS (SELECT FROM gatewong.jobs WHERE job_key='probe:CH0000000001:1:0') OR
       NOT EXISTS (SELECT FROM gatewong.admin_audit WHERE object_id='1' AND details->>'request_id'='req') OR
       NOT EXISTS (SELECT FROM gatewong.daily_reports WHERE summary='{"count":2}') OR
       NOT EXISTS (SELECT FROM gatewong.api_keys WHERE digest=decode(repeat('01',32),'hex')) OR
       NOT EXISTS (SELECT FROM gatewong.channels WHERE secret_key_version=2 AND verified_version=config_version) OR
       to_regnamespace('gw_old') IS NOT NULL OR
       has_table_privilege('legacy_reader','gatewong.legacy_ids','SELECT')
    THEN RAISE EXCEPTION 'legacy data check failed'; END IF;
END $$;
