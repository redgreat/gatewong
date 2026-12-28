# Sourced by cutover.sh in the isolated cluster, after two successful live calls.
pair=$(erl +S 2:2 -noshell -pa _build/default/lib/gatewong/ebin -eval '
    {ok,C,N,2}=gw_upstream:encrypt(<<"CH0000000002">>,<<"test-channel-key">>),
    io:format("~s:~s",[binary:encode_hex(C),binary:encode_hex(N)]),halt().')
query -v cipher="${pair%:*}" -v nonce="${pair#*:}" -v origin="$GW_PRIVATE_UPSTREAM_ORIGINS" <<'SQL'
BEGIN;
INSERT INTO gatewong.providers(name) VALUES ('extra');
INSERT INTO gatewong.channels(provider_id,name,base_url,billing_mode,secret_ciphertext,secret_nonce,
    secret_key_version,status,verified_version,ever_activated)
VALUES ('PR0000000002','extra',:'origin','metered',decode(:'cipher','hex'),decode(:'nonce','hex'),2,'active',1,true);
INSERT INTO gatewong.price_policies(name) VALUES ('split');
INSERT INTO gatewong.price_versions(policy_id,version,effective_at,currency,timezone)
VALUES ('PP0000000002',1,'2023-01-01','USD','Asia/Shanghai');
INSERT INTO gatewong.price_periods VALUES
('PV0000000002','ALL',0,720,'{"input_price":"2","output_price":"3"}'),
('PV0000000002','ALL',720,1440,'{"input_price":"2","output_price":"3"}');
INSERT INTO gatewong.channel_models(channel_id,upstream_model,capabilities,price_policy_id)
VALUES ('CH0000000002','model','{"input_token_bound":100,"output_token_bound":8}','PP0000000002');
INSERT INTO gatewong.aliases(name,current_revision,published,price_policy_id)
VALUES ('extra',1,true,'PP0000000002');
INSERT INTO gatewong.routes VALUES ('AL0000000002','CM0000000002',0,1);
INSERT INTO gatewong.alias_revisions(alias_id,revision,candidates,published_by)
VALUES ('AL0000000002',1,'[{"channel_id":"CH0000000002","channel_model_id":"CM0000000002","upstream_model":"model","priority":0,"weight":1,"capabilities":{"input_token_bound":100,"output_token_bound":8}}]','EU0000000001');
INSERT INTO gatewong.api_keys(tenant_id,owner_id,project,prefix,digest)
VALUES ('ET0000000001','EU0000000001','extra','gw_extra',sha256(convert_to('gw_'||lpad('9',43,'0'),'UTF8')));
INSERT INTO gatewong.key_aliases VALUES ('AK0000000002','AL0000000002');
INSERT INTO gatewong.key_limits VALUES ('AK0000000002',10,500,3);
INSERT INTO gatewong.budget_rules VALUES ('AK0000000002','USD','hard',3);
INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)
VALUES ('EU0000000001','new_channel','CH0000000002','{}');
DELETE FROM gatewong.key_aliases WHERE key_id='AK0000000001';
UPDATE gatewong.api_keys SET revoked_at=now() WHERE id='AK0000000001';
SELECT gatewong.refresh_catalog();
COMMIT;
SQL
mkdir "$PGHOST/extra"
(
    export GW_ACCEPT_ROOT="$PWD" GW_ACCEPT_ALIAS=extra PGUSER=legacy_reader
    export GW_ACCEPT_TOKEN="gw_$(printf '%043d' 9)"
    cd "$PGHOST/extra"
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
)
"$db" verify-call "$(cat "$PGHOST/extra/request.id")" extra >/dev/null
query -c "UPDATE gatewong.price_periods SET start_min=721 WHERE start_min=720"
reject 'invalid incremental price periods' "$db" check-delta
query -c "UPDATE gatewong.price_periods SET start_min=720 WHERE start_min=721"
query -c "UPDATE gatewong.price_versions SET version=9 WHERE id='PV0000000001'"
reject 'immutable history conflict' "$db" check-delta
query -c "UPDATE gatewong.price_versions SET version=1 WHERE id='PV0000000001'"
third="$PGHOST/config.tsv"
"$db" check-delta "$third" >/dev/null
reject 'stale delta report' "$db" recover-delta "$second"
(export GW_CHANNEL_KEY_VERSION=3; reject 'target GW_CHANNEL_KEY_VERSION' "$db" recover-delta "$third")
query -c "UPDATE gatewong.channels SET secret_ciphertext=(SELECT secret_ciphertext FROM gatewong.channels WHERE name='legacy') WHERE name='extra'"
reject 'stored key version 2' "$db" recover-delta "$third"
query -v cipher="${pair%:*}" <<'SQL'
UPDATE gatewong.channels SET secret_ciphertext=decode(:'cipher','hex') WHERE name='extra';
SQL
fingerprint > "$PGHOST/live-config"
query -c "ALTER TABLE gw_cutover.recovered ADD CONSTRAINT inject_config CHECK (tbl<>'channels') NOT VALID"
reject 'inject_config' "$db" recover-delta "$third"
test "$(query -c 'SELECT count(*) FROM gw_old.channels')" = 1
test "$(query -c "SELECT count(*) FROM gw_old.key_aliases WHERE key_id='key'")" = 1
reject 'writes frozen' query -c 'DELETE FROM gw_old.channels WHERE false'
query -c 'ALTER TABLE gw_cutover.recovered DROP CONSTRAINT inject_config'
(export GW_CHANNEL_KEY_VERSION=1; "$db" recover-delta "$third" >/dev/null)
credential() {
    query -c "SELECT id,secret_key_version,encode(secret_ciphertext,'hex'),encode(secret_nonce,'hex') FROM gw_old.channels WHERE name='extra'"
}
saved=$(credential)
test "$(query -c 'SELECT count(*) FROM gw_cutover.config_ids')" = 7
test "$(query -c "SELECT secret_key_version FROM gw_old.channels WHERE name='extra'")" = 1
"$db" recover-delta "$third" >/dev/null
test "$(credential)" = "$saved"
fingerprint > "$PGHOST/config-after"
cmp "$PGHOST/live-config" "$PGHOST/config-after"
"$db" check-delta >/dev/null

# A later permission change invalidates approval and cannot resurrect revoked credentials.
query -c "UPDATE gatewong.api_keys SET revoked_at=NULL WHERE id='AK0000000001'"
reject 'revoked key cannot be reactivated' "$db" check-delta
query -c "UPDATE gatewong.api_keys SET revoked_at=(SELECT revoked_at FROM gw_old.api_keys WHERE id='key') WHERE id='AK0000000001'"
query -c "UPDATE gatewong.key_limits SET rpm=12 WHERE key_id='AK0000000002'"
reject 'stale delta report' "$db" rollback-released "$third"
final_report="$PGHOST/final.tsv"
"$db" check-delta "$final_report" >/dev/null
"$db" recover-delta "$final_report" >/dev/null
test "$(credential)" = "$saved"
