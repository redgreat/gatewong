# Start from the P23 checkpoint. A returns to /rotated, B returns to its starting
# endpoint and key. Use real catalog edits and probes before removing historical evidence.
ERL_CRASH_DUMP=/dev/null PGUSER=legacy_reader GW_CHANNEL_KEY_VERSION=2 erl +S 2:2 -noshell -pa _build/default/lib/*/ebin -eval '
    logger:set_primary_config(level, emergency),
    application:load(gatewong),
    application:set_env(gatewong, http_ip, {127,0,0,1}),
    application:set_env(gatewong, http_port, 0),
    application:set_env(gatewong, jobs_enabled, false),
    {ok,_}=application:ensure_all_started(gatewong),
    Origin=list_to_binary(os:getenv("GW_PRIVATE_UPSTREAM_ORIGINS")),
    Edit=fun(Action,Id,Data) ->
        {ok,R}=gw_catalog:write(Action,Id,Data,<<"EU0000000001">>), R
    end,
    lists:foreach(fun({Id,Versions}) ->
        lists:foreach(fun(V) ->
            {Path,Secret}=case Id of
                <<"CH0000000001">> when V rem 2=:=1 -> {<<"/rotated">>,<<"rotated-channel-key">>};
                <<"CH0000000002">> when V=:=2 -> {<<"/rotated">>,<<"rotated-channel-key">>};
                _ -> {<<>>,<<"test-channel-key">>}
            end,
            #{<<"config_version">>:=V}=Edit(edit_channel,Id,#{
                <<"base_url">>=><<Origin/binary,Path/binary>>,<<"secret">>=>Secret})
        end,Versions),
        #{<<"ok">>:=true}=Edit(test_channel,Id,#{}),
        #{<<"status">>:=<<"active">>}=Edit(activate_channel,Id,#{})
    end,[{<<"CH0000000001">>,lists:seq(5,9)},{<<"CH0000000002">>,[2,3]}]),
    ok=application:stop(gatewong),halt().'
query <<'SQL'
UPDATE gatewong.admin_audit a SET details=details-'rotation_digest'
WHERE action='edit_channel' AND NOT EXISTS (SELECT FROM gw_old.admin_audit o WHERE o.id=a.id);
DELETE FROM gatewong.admin_audit WHERE action='edit_channel' AND object_id='CH0000000001'
    AND details->>'config_version' IN ('5','7','9');
SQL
mkdir "$PGHOST/multi"
(
    export GW_ACCEPT_ROOT="$PWD" GW_ACCEPT_ALIAS=demo PGUSER=legacy_reader
    export GW_ACCEPT_TOKEN="gw_$(printf '%043d' 9)"
    cd "$PGHOST/multi"
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
)
multi_id=$(cat "$PGHOST/multi/request.id")
"$db" verify-call "$multi_id" demo >/dev/null
reject 'manual channel review required' "$db" check-delta
review_log="$PGHOST/multi.log"
multi_report="$PGHOST/multi.tsv"
"$db" review-delta "$multi_report" > "$review_log"
grep -Fq '[[5, 5], [7, 7], [9, 9]]' "$review_log"
if grep -Eq 'test-channel-key|rotated-channel-key|http://' "$review_log" "$multi_report"; then exit 1; fi
gap_hash=$(review_hash CH0000000001 version_gap)
chain_hash=$(review_hash CH0000000002 legacy_chain)
test "${#gap_hash}" = 64
test "${#chain_hash}" = 64
"$db" confirm-delta "$multi_report" CH0000000001 "$gap_hash" GW-004 >/dev/null
"$db" confirm-delta "$multi_report" CH0000000002 "$chain_hash" GW-005 >/dev/null
# A contradiction is isolated and cannot use P24 gap approvals.
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{previous,config_version}','8') WHERE action='edit_channel' AND details->>'config_version'='8'"
"$db" review-delta "$PGHOST/broken.tsv" > "$PGHOST/broken.log"
grep -Fq 'same_version_conflict' "$PGHOST/broken.log"
reject 'external channel evidence required' "$db" recover-delta "$PGHOST/broken.tsv"
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{previous,config_version}','7') WHERE action='edit_channel' AND details->>'config_version'='8'"
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{previous,config_version}','5') WHERE action='edit_channel' AND details->>'config_version'='8'"
reject 'channel edit history conflict' "$db" recover-delta "$multi_report"
query -c "UPDATE gatewong.admin_audit SET details=jsonb_set(details,'{previous,config_version}','7') WHERE action='edit_channel' AND details->>'config_version'='8'"
# Loss of additional evidence invalidates both approvals even if the final channel has not changed.
query -c "DELETE FROM gatewong.admin_audit WHERE action='edit_channel' AND object_id='CH0000000001' AND details->>'config_version' IN ('6','8')"
reject 'manual channel review required' "$db" recover-delta "$multi_report"
reject 'stale delta report' "$db" confirm-delta "$multi_report" CH0000000001 "$gap_hash" GW-004
multi_report="$PGHOST/multi-final.tsv"
"$db" review-delta "$multi_report" > "$review_log"
grep -Fq '[[5, 9]]' "$review_log"
reject 'invalid channel' "$db" confirm-delta "$multi_report" CH0000000001 "$gap_hash" GW-006
gap_hash=$(review_hash CH0000000001 version_gap)
chain_hash=$(review_hash CH0000000002 legacy_chain)
"$db" confirm-delta "$multi_report" CH0000000001 "$gap_hash" GW-006 >/dev/null
reject 'manual channel review required' "$db" recover-delta "$multi_report"
"$db" confirm-delta "$multi_report" CH0000000002 "$chain_hash" GW-007 >/dev/null
# A stored scope must match its fingerprint, not just the channel and ticket.
query -c "UPDATE gw_cutover.channel_reviews SET scope=jsonb_set(scope,'{gaps}','[]') WHERE ticket='GW-006'"
reject 'manual channel review required' "$db" recover-delta "$multi_report"
query -c "UPDATE gw_cutover.channel_reviews SET scope=jsonb_set(scope,'{gaps}','[[5,9]]') WHERE ticket='GW-006'"
reject 'recover-delta required' "$db" rollback-released "$multi_report"
fingerprint > "$PGHOST/multi-before"
query -c "ALTER TABLE gw_cutover.channel_reviews ADD CONSTRAINT inject_multi CHECK (ticket<>'GW-006' OR applied_at IS NULL)"
reject 'inject_multi' "$db" recover-delta "$multi_report"
test "$(legacy_cipher)" = "$reviewed_secret"
test "$(query -c "SELECT config_version FROM gw_old.channels WHERE name='renamed'")" = 4
reject 'writes frozen' query -c 'UPDATE gw_old.channels SET name=name WHERE false'
query -c 'ALTER TABLE gw_cutover.channel_reviews DROP CONSTRAINT inject_multi'
"$db" recover-delta "$multi_report" >/dev/null
multi_secret=$(legacy_cipher)
test "$multi_secret" != "$reviewed_secret"
test "$(query -c "SELECT count(*) FROM gw_cutover.channel_reviews WHERE ticket IN ('GW-006','GW-007') AND applied_at IS NOT NULL")" = 2
test "$(query -c "SELECT scope->'gaps' FROM gw_cutover.channel_reviews WHERE ticket='GW-006'")" = '[[5, 9]]'
test "$(query -c "SELECT count(*) FROM gw_old.admin_audit WHERE action='edit_channel' AND details->>'config_version' IN ('5','6','7','8','9')")" = 0
"$db" recover-delta "$multi_report" >/dev/null
test "$(legacy_cipher)" = "$multi_secret"
fingerprint > "$PGHOST/multi-after"
cmp "$PGHOST/multi-before" "$PGHOST/multi-after"
echo 'Multi-version gaps, repeated rotations, invalidated approvals and atomic recovery passed.'
