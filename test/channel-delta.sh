# Sourced inside the temporary cluster after P21 recovery. Use the real catalog transactions.
legacy_cipher() {
    query -c "SELECT encode(secret_ciphertext||secret_nonce,'hex') FROM gw_old.channels WHERE id='0123456789abcdef0123456789abcdef'"
}
old_secret=$(legacy_cipher)
old_bills=$(query -c "SELECT md5(jsonb_agg(to_jsonb(c) ORDER BY request_id,seq,kind)::text) FROM gw_old.cost_entries c")
ERL_CRASH_DUMP=/dev/null PGUSER=legacy_reader erl +S 2:2 -noshell -pa _build/default/lib/*/ebin -eval '
    logger:set_primary_config(level, emergency),
    application:load(gatewong),
    application:set_env(gatewong, http_ip, {127,0,0,1}),
    application:set_env(gatewong, http_port, 0),
    application:set_env(gatewong, jobs_enabled, false),
    {ok,_}=application:ensure_all_started(gatewong),
    Edit = fun(Action, Id, Data) ->
        {ok,R}=gw_catalog:write(Action, Id, Data, <<"EU0000000001">>),
        false=maps:is_key(<<"rotation_digest">>, R),
        R
    end,
    Id = <<"CH0000000001">>,
    #{<<"config_version">>:=1}=Edit(edit_channel,Id,#{<<"name">>=><<"renamed">>}),
    Url = list_to_binary(os:getenv("GW_PRIVATE_UPSTREAM_ORIGINS")++"/rotated"),
    #{<<"config_version">>:=2}=Edit(edit_channel,Id,#{<<"base_url">>=>Url}),
    #{<<"status">>:=<<"pending">>,<<"config_version">>:=3}=
        Edit(edit_channel,Id,#{<<"secret">>=><<"rotated-channel-key">>}),
    #{<<"ok">>:=true}=Edit(test_channel,Id,#{}),
    #{<<"status">>:=<<"active">>}=Edit(activate_channel,Id,#{}),
    #{<<"config_version">>:=1}=Edit(edit_channel,<<"CH0000000002">>,#{<<"billing_mode">>=><<"subscription">>}),
    ok=application:stop(gatewong),halt().'
query -c "INSERT INTO gatewong.key_aliases VALUES ('AK0000000002','AL0000000001')"
mkdir "$PGHOST/rotated"
(
    export GW_ACCEPT_ROOT="$PWD" GW_ACCEPT_ALIAS=demo PGUSER=legacy_reader
    export GW_ACCEPT_TOKEN="gw_$(printf '%043d' 9)"
    cd "$PGHOST/rotated"
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
)
rotated_id=$(cat "$PGHOST/rotated/request.id")
"$db" verify-call "$rotated_id" demo >/dev/null
test "$(query -c "SELECT count(*) FROM gatewong.admin_audit WHERE details::text LIKE '%rotated-channel-key%'")" = 0
edit_report="$PGHOST/edits.tsv"
"$db" check-delta "$edit_report" >/dev/null
reject 'stale delta report' "$db" rollback-released "$final_report"
query -c "UPDATE gatewong.channels SET name='untracked' WHERE name='renamed'"
reject 'external channel evidence required' "$db" recover-delta "$edit_report"
query -c "UPDATE gatewong.channels SET name='renamed' WHERE name='untracked'"
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{previous,config_version}','99') WHERE action='edit_channel' AND details->>'rotation_digest' IS NOT NULL"
reject 'channel edit history conflict' "$db" check-delta
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{previous,config_version}','2') WHERE action='edit_channel' AND details->>'rotation_digest' IS NOT NULL"
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{ok}','false') WHERE action='test_channel'"
reject 'missing channel probe' "$db" check-delta
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{ok}','true') WHERE action='test_channel'"
query -c "UPDATE gatewong.channels SET secret_ciphertext=set_byte(secret_ciphertext,0,get_byte(secret_ciphertext,0)#1) WHERE name='renamed'"
reject 'channel credential conflict' "$db" check-delta
query -c "UPDATE gatewong.channels SET secret_ciphertext=set_byte(secret_ciphertext,0,get_byte(secret_ciphertext,0)#1) WHERE name='renamed'"
query -c "UPDATE gw_cutover.channel_seals SET frozen=set_byte(frozen,0,get_byte(frozen,0)#1) WHERE target='gatewong'::regnamespace"
reject 'frozen channel credential conflict' "$db" recover-delta "$edit_report"
query -c "UPDATE gw_cutover.channel_seals SET frozen=set_byte(frozen,0,get_byte(frozen,0)#1) WHERE target='gatewong'::regnamespace"
fingerprint > "$PGHOST/edited"
query -c "ALTER TABLE gw_cutover.recovered ADD CONSTRAINT inject_rotation CHECK (tbl<>'channels') NOT VALID"
reject 'inject_rotation' "$db" recover-delta "$edit_report"
test "$(legacy_cipher)" = "$old_secret"
test "$(query -c "SELECT name FROM gw_old.channels WHERE name='legacy'")" = legacy
reject 'writes frozen' query -c 'UPDATE gw_old.channels SET name=name WHERE false'
query -c "ALTER TABLE gw_cutover.recovered DROP CONSTRAINT inject_rotation"
(export GW_CHANNEL_KEY_VERSION=1; "$db" recover-delta "$edit_report" >/dev/null)
rotated_secret=$(legacy_cipher)
test "$rotated_secret" != "$old_secret"
test "$(credential)" = "$saved"
test "$(query -c "SELECT secret_key_version,config_version,verified_version,status FROM gw_old.channels WHERE name='renamed'")" = '1|3|3|active'
"$db" recover-delta "$edit_report" >/dev/null
test "$(legacy_cipher)" = "$rotated_secret"
fingerprint > "$PGHOST/edited-after"
cmp "$PGHOST/edited" "$PGHOST/edited-after"
