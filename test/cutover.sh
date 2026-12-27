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
fingerprint > "$PGHOST/original"
query -U legacy_reader >/dev/null <<SQL &
\! echo online > "$PGHOST/connected"
SELECT pg_sleep(4);
SQL
client=$!
wait_file "$PGHOST/connected"
reject 'stop runtime connections' switch
wait "$client"
query -U legacy_reader >/dev/null <<SQL &
BEGIN;
UPDATE gatewong.providers SET name='uncommitted';
\! echo held > "$PGHOST/locked"
SELECT pg_sleep(8);
ROLLBACK;
SQL
writer=$!
wait_file "$PGHOST/locked"
reject 'lock timeout' switch
wait "$writer"
# Force a failure after the schema swap and data conversion.
(export GW_CHANNEL_KEY_VERSION=3; reject 'channel re-encryption failed' switch)
fingerprint > "$PGHOST/unchanged"
cmp "$PGHOST/original" "$PGHOST/unchanged"
switch >/dev/null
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
query -U legacy_reader -c "INSERT INTO gatewong.providers(name) VALUES('after release')"
reject 'writes frozen' query -c 'DELETE FROM gw_old.providers WHERE false'
echo 'Cutover, locking, guarded rollback, channel acceptance and budget checks passed.'
