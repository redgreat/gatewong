# Emulate pre-P22 combined edits and an absent edit record after the last good checkpoint.
ERL_CRASH_DUMP=/dev/null PGUSER=legacy_reader erl +S 2:2 -noshell -pa _build/default/lib/*/ebin -eval '
    logger:set_primary_config(level, emergency),
    application:load(gatewong),
    application:set_env(gatewong, http_ip, {127,0,0,1}),
    application:set_env(gatewong, http_port, 0),
    application:set_env(gatewong, jobs_enabled, false),
    {ok,_}=application:ensure_all_started(gatewong),
    Id = <<"CH0000000001">>,
    Edit = fun(Action, Channel, Data) ->
        {ok,R}=gw_catalog:write(Action, Channel, Data, <<"EU0000000001">>), R
    end,
    #{<<"config_version">>:=4}=Edit(edit_channel,Id,#{
        <<"base_url">>=>list_to_binary(os:getenv("GW_PRIVATE_UPSTREAM_ORIGINS")),
        <<"secret">>=><<"test-channel-key">>}),
    #{<<"ok">>:=true}=Edit(test_channel,Id,#{}),
    #{<<"status">>:=<<"active">>}=Edit(activate_channel,Id,#{}),
    Edit(edit_channel,<<"CH0000000002">>,#{<<"name">>=><<"reviewed">>}),
    ok=application:stop(gatewong),halt().'
query <<'SQL'
UPDATE gatewong.admin_audit SET details=details-'rotation_digest'
WHERE action='edit_channel' AND object_id='CH0000000001' AND details->>'config_version'='4';
DELETE FROM gatewong.admin_audit WHERE action='edit_channel' AND details->>'name'='reviewed';
SQL
mkdir "$PGHOST/reviewed"
(
    export GW_ACCEPT_ROOT="$PWD" GW_ACCEPT_ALIAS=demo PGUSER=legacy_reader
    export GW_ACCEPT_TOKEN="gw_$(printf '%043d' 9)"
    cd "$PGHOST/reviewed"
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
)
review_id=$(cat "$PGHOST/reviewed/request.id")
"$db" verify-call "$review_id" demo >/dev/null
reject 'manual channel review required' "$db" check-delta
export GW_CHANNEL_KEY_VERSION=1
review_report="$PGHOST/review.tsv"
review_log="$PGHOST/review.log"
"$db" review-delta "$review_report" > "$review_log"
if grep -Eq 'test-channel-key|rotated-channel-key|http://' "$review_log" "$review_report"; then exit 1; fi
review_hash() {
    awk -F'|' -v key="$1" -v reason="$2" '{gsub(/ /,""); if ($1==key && $2==reason) print $(NF-1)}' "$review_log"
}
first_hash=$(review_hash CH0000000001 legacy_endpoint)
second_hash=$(review_hash CH0000000002 missing_edit)
test "${#first_hash}" = 64
test "${#second_hash}" = 64
reject 'manual channel review required' "$db" recover-delta "$review_report"
reject 'invalid channel' "$db" confirm-delta "$review_report" CH0000000002 "$first_hash" GW-001
confirm_first() {
    "$db" confirm-delta "$review_report" CH0000000001 "$first_hash" GW-001 >/dev/null
}
confirm_first
confirm_first
reject 'conflicting or consumed' "$db" confirm-delta "$review_report" CH0000000001 "$first_hash" GW-002
reject 'manual channel review required' "$db" recover-delta "$review_report"
query -c "UPDATE gatewong.key_limits SET rpm=14 WHERE key_id='AK0000000002'"
reject 'stale delta report' "$db" confirm-delta "$review_report" CH0000000002 "$second_hash" GW-003
query -c "UPDATE gatewong.key_limits SET rpm=12 WHERE key_id='AK0000000002'"
"$db" confirm-delta "$review_report" CH0000000002 "$second_hash" GW-003 >/dev/null
"$db" check-delta >/dev/null
(export GW_CHANNEL_KEY_VERSION=2; reject 'manual channel review required' "$db" recover-delta "$review_report")
reject 'recover-delta required' "$db" rollback-released "$review_report"
fingerprint > "$PGHOST/review-live"
query -c "ALTER TABLE gw_cutover.channel_reviews ADD CONSTRAINT inject_review CHECK(applied_at IS NULL)"
reject 'inject_review' "$db" recover-delta "$review_report"
test "$(legacy_cipher)" = "$rotated_secret"
test "$(credential)" = "$saved"
test "$(query -c 'SELECT count(*) FROM gw_cutover.channel_reviews WHERE applied_at IS NULL')" = 2
reject 'writes frozen' query -c 'DELETE FROM gw_old.channels WHERE false'
query -c 'ALTER TABLE gw_cutover.channel_reviews DROP CONSTRAINT inject_review'
"$db" recover-delta "$review_report" >/dev/null
reviewed_secret=$(legacy_cipher)
test "$reviewed_secret" != "$rotated_secret"
test "$(query -c "SELECT config_version,secret_key_version FROM gw_old.channels WHERE name='renamed'")" = '4|1'
test "$(query -c "SELECT count(*) FROM gw_old.channels WHERE name='reviewed'")" = 1
test "$(query -c 'SELECT count(*) FROM gw_cutover.channel_reviews WHERE applied_at IS NOT NULL AND reviewer=session_user')" = 2
"$db" recover-delta "$review_report" >/dev/null
test "$(legacy_cipher)" = "$reviewed_secret"
reject 'invalid channel' "$db" confirm-delta "$review_report" CH0000000001 "$first_hash" GW-001
fingerprint > "$PGHOST/review-after"
cmp "$PGHOST/review-live" "$PGHOST/review-after"
echo 'Legacy mixed edit, missing audit, per-channel confirmation, idempotency and transactional recovery passed.'
