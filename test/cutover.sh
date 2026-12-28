# Sourced by db-upgrade.sh only inside the private temporary PostgreSQL cluster.
createdb -O legacy_owner gw_switch
createdb -O legacy_owner gw_reject
createdb -O legacy_owner gw_validation
export PGDATABASE=gw_switch PGUSER=legacy_owner
escript test/cutover_upstream.escript "$PGHOST" &
mock=$!
trap 'kill "$mock" 2>/dev/null || true; wait "$mock" || true' EXIT
wait_file() {
    n=0
    until [ -s "$1" ]; do
        n=$((n+1))
        [ "$n" -lt 150 ] || exit 1
        sleep 0.1
    done
}
wait_file "$PGHOST/origin"
export GW_PRIVATE_UPSTREAM_ORIGINS="$(cat "$PGHOST/origin")"
export GW_EADM_TENANT=ET0000000001 GW_EADM_SCHEMA=eadm_fixture
export GW_ACCEPT_TOKEN="gw_$(printf '%043d' 7)"
export GW_CHANNEL_KEYS='{"1":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","2":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="}'
export GW_CHANNEL_KEY_VERSION=1
pair=$(erl +S 2:2 -noshell -pa _build/default/lib/gatewong/ebin -eval '
    {ok,C,N,1}=gw_upstream:encrypt(<<"0123456789abcdef0123456789abcdef">>,<<"test-channel-key">>),
    io:format("~s:~s",[binary:encode_hex(C),binary:encode_hex(N)]),halt().')
export GW_CHANNEL_KEY_VERSION=2
query -v cipher="${pair%:*}" -v nonce="${pair#*:}" -f priv/db/legacy/schema.sql -f test/legacy.sql >/dev/null
query -v origin="$GW_PRIVATE_UPSTREAM_ORIGINS" <<'SQL'
UPDATE gatewong.channels SET base_url=:'origin';
UPDATE gatewong.price_periods SET rates='{"input_price":"1","output_price":"2"}';
UPDATE gatewong.channel_models SET capabilities='{"input_token_bound":100,"output_token_bound":8}';
UPDATE gatewong.alias_revisions SET candidates=jsonb_set(candidates,'{0,capabilities}',
    '{"input_token_bound":100,"output_token_bound":8}');
UPDATE gatewong.api_keys SET digest=sha256(convert_to('gw_'||lpad('7',43,'0'),'UTF8'));
GRANT USAGE ON SCHEMA gatewong TO legacy_reader;
GRANT SELECT,UPDATE ON gatewong.providers TO legacy_reader;
SQL
for database in gw_validation gw_switch gw_reject; do
query -d "$database" <<'SQL'
CREATE SCHEMA eadm_fixture;
CREATE TABLE eadm_fixture.eadm_user(id char(12),tenantid char(12),userstatus integer,deleted boolean);
INSERT INTO eadm_fixture.eadm_user VALUES ('EU0000000001','ET0000000001',0,false);
GRANT USAGE ON SCHEMA eadm_fixture TO legacy_reader;
GRANT SELECT ON eadm_fixture.eadm_user TO legacy_reader;
SQL
done
report=$PGHOST/cutover.tsv
"$db" preflight-text "$report" >/dev/null
switch() { "$db" cutover-text legacy_reader "$report"; }
query -c "UPDATE gatewong.providers SET name='stale'"
reject 'source changed since preflight' switch
query -c "UPDATE gatewong.providers SET name='test'"
query -c "UPDATE gatewong.requests SET status='running'"
reject 'drain calls' switch
query -c "UPDATE gatewong.requests SET status='completed'"
query -c 'CREATE VIEW public.external_provider AS SELECT id FROM gatewong.providers'
reject 'external view or foreign key' switch
query -c 'DROP VIEW public.external_provider'
fingerprint > "$PGHOST/original"
query -U legacy_reader >/dev/null <<SQL &
\! echo online > "$PGHOST/connected"
\! i=0; while [ ! -f "$PGHOST/disconnect" ] && [ \$i -lt 200 ]; do sleep .1; i=\$((i+1)); done
SQL
client=$!
wait_file "$PGHOST/connected"
reject 'stop runtime connections' switch
touch "$PGHOST/disconnect"
wait "$client"
query -U legacy_reader >/dev/null <<SQL &
BEGIN;
UPDATE gatewong.providers SET name='uncommitted';
\! echo held > "$PGHOST/locked"
\! i=0; while [ ! -f "$PGHOST/unlock" ] && [ \$i -lt 200 ]; do sleep .1; i=\$((i+1)); done
ROLLBACK;
SQL
writer=$!
wait_file "$PGHOST/locked"
reject 'lock timeout' switch
touch "$PGHOST/unlock"
wait "$writer"
# Force a failure after the schema swap and data conversion.
(export GW_CHANNEL_KEY_VERSION=3; reject 'channel re-encryption failed' switch)
fingerprint > "$PGHOST/unchanged"
cmp "$PGHOST/original" "$PGHOST/unchanged"
switch >/dev/null
reject 'writes frozen' "$db" backup "$PGHOST/frozen"
reject 'writes frozen' query -U legacy_reader -c "UPDATE gw_old.providers SET name='blocked'"
reject 'writes frozen' query -c 'TRUNCATE gatewong.admin_audit'
reject 'business acceptance required' "$db" release-text
reject 'separate database' "$db" accept-text gw_switch demo
(export GW_ACCEPT_TOKEN="gw_$(printf '%043d' 8)"; reject 'acceptance models HTTP 401' "$db" accept-text gw_reject demo)
test ! -f "$PGHOST/calls"
reject 'business acceptance required' "$db" release-text
"$db" rollback-text >/dev/null
fingerprint > "$PGHOST/rollback"
cmp "$PGHOST/original" "$PGHOST/rollback"
query -U legacy_reader -c "UPDATE gatewong.providers SET name='test'"
switch >/dev/null
"$db" check-text "$report" >/dev/null
"$db" accept-text gw_validation demo
"$db" cutover-status | grep accepted
test "$(wc -l < "$PGHOST/calls")" -eq 1
test "$(query -d gw_validation -c "SELECT spent,reserved FROM gatewong.budget_buckets WHERE period>'2022-01-01'")" = '0.00001100|0.00000000'
test "$(query -c "SELECT count(*) FROM gatewong.requests")" = 1
"$db" release-text >/dev/null
# Exercise the actual released gateway too. This request must remain after refused rollback.
(
    export GW_ACCEPT_ROOT="$PWD" GW_ACCEPT_ALIAS=demo PGUSER=legacy_reader
    cd "$PGHOST"
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
)
live_id=$(cat "$PGHOST/request.id")
"$db" verify-call "$live_id" demo >/dev/null
reject 'acceptance settlement failed' "$db" verify-call 1 demo
reject 'no reversible cutover' "$db" rollback-text
test "$(query -c "SELECT spent,reserved FROM gatewong.budget_buckets WHERE period>'2022-01-01'")" = '0.00001100|0.00000000'
test "$(wc -l < "$PGHOST/calls")" -eq 2
query -c "ALTER TABLE gw_old.requests ADD COLUMN unexpected text"
reject 'schema mismatch' "$db" check-delta
query -c "ALTER TABLE gw_old.requests DROP COLUMN unexpected"
query -c "UPDATE gatewong.channels SET base_url='http://127.0.0.1'; SELECT gatewong.refresh_catalog()"
reject 'unsupported configuration change: channels' "$db" check-delta
query -c "UPDATE gatewong.channels SET base_url=(SELECT base_url FROM gw_old.channels); SELECT gatewong.refresh_catalog()"
first="$PGHOST/first-delta.tsv"
"$db" check-delta "$first" >/dev/null
reject 'recover-delta required' "$db" rollback-released "$first"
"$db" recover-delta "$first" >/dev/null
test "$(query -c "SELECT count(*) FROM gw_old.requests")" = 2
test "$(query -c "SELECT count(*) FROM gw_old.attempts WHERE upstream_request_id='vendor-id'")" = 1
reject 'writes frozen' query -c 'DELETE FROM gw_old.providers WHERE false'

# Another live request and a vendor correction invalidate the earlier approval.
mkdir "$PGHOST/again"
(
    export GW_ACCEPT_ROOT="$PWD" GW_ACCEPT_ALIAS=demo PGUSER=legacy_reader
    cd "$PGHOST/again"
    escript "$GW_ACCEPT_ROOT/script/accept.escript"
)
query -v id="$live_id" <<'SQL'
INSERT INTO gatewong.statement_lines(request_id,seq,channel_id,currency,amount,evidence,actor_id)
SELECT request_id,seq,(SELECT id FROM gatewong.channels),'USD',0.000013,'vendor-2','EU0000000001'
FROM gatewong.attempts WHERE request_id=:id;
INSERT INTO gatewong.corrections(request_id,seq,currency,amount,evidence,actor_id)
VALUES (:id,1,'USD',0.000013,'vendor-2','EU0000000001');
INSERT INTO gatewong.admin_audit(actor_id,action,object_id,details)
VALUES ('EU0000000001','reconcile',:'id','{}');
SQL
reject 'budget bucket spent or reserved mismatch' "$db" check-delta
query -c "UPDATE gatewong.budget_buckets SET spent=spent+0.000002 WHERE period>'2022-01-01'"
reject 'stale delta report' "$db" rollback-released "$first"
second="$PGHOST/second-delta.tsv"
"$db" check-delta "$second" >/dev/null
fingerprint > "$PGHOST/live"
query -c "ALTER TABLE gw_cutover.recovered ADD CONSTRAINT inject_recovery CHECK (tbl<>'requests') NOT VALID"
reject 'inject_recovery' "$db" recover-delta "$second"
test "$(query -c 'SELECT count(*) FROM gw_old.requests')" = 2
test "$(query -c "SELECT spent FROM gw_old.budget_buckets WHERE period>'2022-01-01'")" = '0.00001100'
reject 'writes frozen' query -c 'DELETE FROM gw_old.requests WHERE false'
query -c 'ALTER TABLE gw_cutover.recovered DROP CONSTRAINT inject_recovery'
"$db" recover-delta "$second" >/dev/null
checkpoint_digest() {
    query -c 'SELECT md5(jsonb_agg(to_jsonb(r) ORDER BY tbl)::text) FROM gw_cutover.recovered r'
}
digest=$(checkpoint_digest)
"$db" recover-delta "$second" >/dev/null
test "$(checkpoint_digest)" = "$digest"
test "$(query -c 'SELECT count(*) FROM gw_cutover.request_ids')" = 2
query -c "ALTER TABLE gw_cutover.runs ADD CONSTRAINT inject_return CHECK (phase<>'rolled_back') NOT VALID"
reject 'inject_return' "$db" rollback-released "$second"
reject 'writes frozen' query -c 'DELETE FROM gw_old.requests WHERE false'
query -U legacy_reader -c 'SELECT * FROM gatewong.requests LIMIT 0'
fingerprint > "$PGHOST/after"
cmp "$PGHOST/live" "$PGHOST/after"
query -c 'ALTER TABLE gw_cutover.runs DROP CONSTRAINT inject_return'
query -c "UPDATE gw_cutover.request_ids SET legacy_id='wrong' WHERE request_id=$live_id"
reject 'recovered request mapping mismatch' "$db" rollback-released "$second"
query -c "UPDATE gw_cutover.request_ids SET legacy_id=(SELECT request_id FROM gw_old.statement_lines WHERE evidence='vendor-2') WHERE request_id=$live_id"
. ./test/config-delta.sh
. ./test/channel-delta.sh
. ./test/review-delta.sh
. ./test/multi-delta.sh
. ./test/evidence-delta.sh
target=$(query -c "SELECT 'gatewong'::regnamespace::oid")
"$db" rollback-released "$evidence_report" >/dev/null
reject 'writes frozen' query -c "DELETE FROM gw_rejected_$target.requests WHERE false"
"$db" preflight-text >/dev/null
test "$(query -c 'SELECT count(*) FROM gatewong.requests')" = 7
test "$(query -c "SELECT reserved FROM gatewong.budget_buckets WHERE period='2022-01-01'")" = '0.33000000'
test "$(query -c "SELECT spent,reserved FROM gatewong.budget_buckets WHERE key_id='key' AND period>'2022-01-01'")" = '0.00002400|0.00000000'
test "$(query -c "SELECT count(*) FROM gatewong.cost_entries c JOIN gw_cutover.request_ids m ON c.request_id=m.legacy_id WHERE m.target=$target")" = 12
test "$(query -c "SELECT c.amount FROM gatewong.corrections c JOIN gatewong.statement_lines s USING(request_id,seq,amount) JOIN gatewong.admin_audit a ON a.object_id=c.request_id WHERE s.evidence='vendor-2'")" = '0.00001300'
echo 'Cutover, acceptance, post-release replay, correction, idempotency and guarded rollback passed.'
test "$(query -c "SELECT count(*) FROM gatewong.api_keys k LEFT JOIN gatewong.key_aliases g ON g.key_id=k.id WHERE k.id='key' AND k.revoked_at IS NOT NULL AND g.alias_id IS NULL")" = 1
linked=$(query <<'SQL'
SELECT count(*),sum(e.amount),sum(b.spent),sum(b.reserved)
FROM gatewong.api_keys k JOIN gatewong.key_aliases g ON g.key_id=k.id
JOIN gatewong.key_limits l USING(key_id)
JOIN gatewong.aliases a ON a.id=g.alias_id
JOIN gatewong.alias_revisions v ON v.alias_id=a.id AND v.revision=a.current_revision
JOIN gatewong.routes r ON r.alias_id=a.id
JOIN gatewong.channel_models m ON m.id=r.channel_model_id
JOIN gatewong.channels c ON c.id=m.channel_id
JOIN gatewong.providers p ON p.id=c.provider_id
JOIN gatewong.price_policies pp ON pp.id=a.price_policy_id AND pp.id=m.price_policy_id
JOIN gatewong.price_versions pv ON pv.policy_id=pp.id
JOIN gatewong.requests q ON q.key_id=k.id AND q.alias_id=a.id
JOIN gatewong.attempts t ON t.request_id=q.id AND t.channel_model_id=m.id
JOIN gatewong.cost_entries e ON e.request_id=q.id AND e.seq=t.seq AND e.version_id=pv.id
JOIN gatewong.reservations h ON h.request_id=q.id AND h.seq=t.seq
JOIN gatewong.budget_buckets b ON (b.key_id,b.period,b.currency)=(h.key_id,h.period,h.currency)
JOIN gatewong.budget_rules br ON br.key_id=b.key_id AND br.currency=b.currency
JOIN gatewong.admin_audit u ON u.object_id=c.id AND u.action='new_channel'
WHERE a.name='extra' AND k.project='extra' AND p.name='extra' AND pp.name='split'
    AND e.kind='purchase' AND h.state='settled' AND br.ceiling=3 AND l.rpm=12
    AND v.candidates->0->>'channel_id'=c.id AND v.candidates->0->>'channel_model_id'=m.id
    AND q.frozen_prices->m.id->'price'->>'version_id'=pv.id
    AND t.purchase_price->>'policy_id'=pp.id AND t.reference_price->>'version_id'=pv.id
    AND (SELECT config->'aliases'->'extra'->>'id' FROM gatewong.snapshot)=a.id;
SQL
)
test "$linked" = '1|0.00001900|0.00005200|0.00000000'
echo 'Reverse configuration, channel re-encryption, grants, prices and linked billing passed.'
test "$(query -c "SELECT md5(jsonb_agg(to_jsonb(c) ORDER BY request_id,seq,kind)::text) FROM gatewong.cost_entries c WHERE request_id NOT IN (SELECT legacy_id FROM gw_cutover.request_ids WHERE target=$target AND request_id IN ($rotated_id,$review_id,$multi_id))")" = "$old_bills"
test "$(query -c "SELECT t.config_version,e.amount,c.name FROM gatewong.attempts t JOIN gatewong.channel_models m ON m.id=t.channel_model_id JOIN gatewong.channels c ON c.id=m.channel_id JOIN gatewong.cost_entries e USING(request_id,seq) JOIN gw_cutover.request_ids i ON i.legacy_id=t.request_id WHERE i.target=$target AND i.request_id=$rotated_id AND e.kind='purchase'")" = '3|0.00001100|renamed'
echo 'Audited edits, rotation, probe, conflict protection, rollback and historical charges passed.'
test "$(query -c "SELECT t.config_version,c.config_version,c.verified_version,c.status FROM gatewong.attempts t JOIN gatewong.channel_models m ON m.id=t.channel_model_id JOIN gatewong.channels c ON c.id=m.channel_id JOIN gw_cutover.request_ids i ON i.legacy_id=t.request_id WHERE i.target=$target AND i.request_id=$multi_id")" = '9|9|9|active'
