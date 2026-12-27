#!/bin/sh
# Called only by script/test-pg.sh inside its dedicated temporary cluster.
set -eu
case "$PGHOST" in /tmp/gw-pg.??????) ;; *) exit 1 ;; esac
db=./script/db.sh
query() { psql -XqAt -v ON_ERROR_STOP=1 "$@"; }
reject() {
    message=$1
    shift
    if "$@" > "$PGHOST/rejected" 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi
    grep -Fq "$message" "$PGHOST/rejected" || { cat "$PGHOST/rejected"; exit 1; }
}
fingerprint() {
    query <<'SQL'
SELECT format('SELECT %L,count(*),md5(string_agg(to_jsonb(t)::text, chr(10) ORDER BY to_jsonb(t)::text)) FROM gatewong.%I t',tablename,tablename)
FROM pg_tables WHERE schemaname='gatewong' ORDER BY tablename \gexec
SELECT format('SELECT %L,last_value,is_called FROM gatewong.%I',sequencename,sequencename)
FROM pg_sequences WHERE schemaname='gatewong' ORDER BY sequencename \gexec
SQL
}

if [ "$1" = cutover ]; then
    . ./test/cutover.sh
    exit
fi

if [ "$1" = text ]; then
    query -c 'CREATE ROLE legacy_reader LOGIN; CREATE ROLE legacy_owner LOGIN'
    createdb -O legacy_owner gw_text
    createdb -O legacy_owner gw_scratch
    createdb -O legacy_owner gw_text12
    export PGDATABASE=gw_text PGUSER=legacy_owner
    export GW_CHANNEL_KEYS='{"1":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","2":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="}'
    export GW_CHANNEL_KEY_VERSION=1
    pair=$(erl +S 2:2 -noshell -pa _build/default/lib/gatewong/ebin -eval '
        {ok,C,N,1}=gw_upstream:encrypt(<<"0123456789abcdef0123456789abcdef">>,<<"test-channel-key">>),
        io:format("~s:~s",[binary:encode_hex(C),binary:encode_hex(N)]),halt().')
    query -v cipher="${pair%:*}" -v nonce="${pair#*:}" -f priv/db/legacy/schema.sql -f test/legacy.sql >/dev/null
    export GW_CHANNEL_KEY_VERSION=2
    "$db" preflight-text "$PGHOST/text12.tsv" >/dev/null
    "$db" backup "$PGHOST/text12"
    query -f priv/db/legacy/protocols.sql
    query -c "UPDATE gatewong.attempts SET upstream_request_id='vendor' WHERE seq=2"
    query -c "UPDATE gatewong.jobs SET channel_id='missing' WHERE kind='probe'"
    reject 'missing legacy reference in channels' "$db" preflight-text
    reject 'missing legacy reference in channels' "$db" migrate-text legacy_reader
    query -c "UPDATE gatewong.jobs SET channel_id='0123456789abcdef0123456789abcdef' WHERE kind='probe'"
    query -c 'ALTER TABLE gatewong.channels ADD COLUMN fork text'
    reject 'schema mismatch' "$db" preflight-text
    reject 'schema mismatch' "$db" rehearse-text legacy_reader gw_scratch
    query -c 'ALTER TABLE gatewong.channels DROP COLUMN fork'
    query -c "UPDATE gatewong.alias_revisions SET candidates=jsonb_set(candidates,'{0,channel_model_id}','\"orphan\"')"
    reject 'invalid legacy alias revision' "$db" preflight-text
    query -c "UPDATE gatewong.alias_revisions SET candidates=jsonb_set(candidates,'{0,channel_model_id}','\"model\"')"
    query -c 'UPDATE gatewong.budget_buckets SET reserved=0'
    reject 'budget bucket spent or reserved mismatch' "$db" preflight-text
    query -c 'UPDATE gatewong.budget_buckets SET reserved=0.33,spent=1'
    reject 'budget bucket spent or reserved mismatch' "$db" migrate-text legacy_reader
    query -c 'UPDATE gatewong.budget_buckets SET spent=1.00000001'
    fingerprint > "$PGHOST/text.before"
    catalog="SELECT oid,relname,relfilenode FROM pg_class WHERE relnamespace='gatewong'::regnamespace ORDER BY oid"
    query -c "$catalog" > "$PGHOST/catalog.before"
    (export GW_CHANNEL_KEYS='{}'; reject 'stored key version 1' "$db" preflight-text)
    (export GW_CHANNEL_KEY_VERSION=3; reject 'target GW_CHANNEL_KEY_VERSION' "$db" preflight-text)
    (export GW_CHANNEL_KEYS='{}'; reject 'channel re-encryption failed' "$db" rehearse-text legacy_reader gw_scratch)
    reject 'separate database' "$db" rehearse-text legacy_reader gw_text
    reject 'missing_runtime' "$db" rehearse-text missing_runtime gw_scratch
    "$db" preflight-text "$PGHOST/baseline.tsv" >/dev/null
    test "$(wc -l < "$PGHOST/baseline.tsv")" -eq 25
    reject 'report already exists' "$db" preflight-text "$PGHOST/baseline.tsv"
    "$db" rehearse-text legacy_reader gw_scratch > "$PGHOST/rehearsal.log"
    grep -F 'Rehearsal passed' "$PGHOST/rehearsal.log"
    query -c "$catalog" > "$PGHOST/catalog.after"
    cmp "$PGHOST/catalog.before" "$PGHOST/catalog.after"
    fingerprint > "$PGHOST/rehearsed"
    cmp "$PGHOST/text.before" "$PGHOST/rehearsed"
    test "$(PGDATABASE=gw_scratch query -c "SELECT to_regnamespace('gatewong') IS NULL")" = t
    (export GW_CHANNEL_KEYS='{}'; reject 'channel re-encryption failed' "$db" migrate-text legacy_reader)
    reject 'missing_runtime' "$db" migrate-text missing_runtime
    fingerprint > "$PGHOST/text.after"
    cmp "$PGHOST/text.before" "$PGHOST/text.after"
    "$db" migrate-text legacy_reader >/dev/null
    query -f test/legacy-check.sql
    "$db" check-text "$PGHOST/baseline.tsv" >/dev/null
    query -c "UPDATE gatewong.legacy_ids SET new_id='lost' WHERE entity='requests'"
    reject 'ID mapping mismatch in requests' "$db" check-text
    query -c "UPDATE gatewong.legacy_ids SET new_id='1' WHERE entity='requests'"
    query -c "UPDATE gatewong.snapshot SET config='{}'"
    reject 'published alias snapshot mismatch' "$db" check-text
    query -c 'SELECT gatewong.refresh_catalog(); UPDATE gatewong.snapshot SET version=version-1' >/dev/null
    query -c "UPDATE gatewong.cost_entries SET amount=100 WHERE kind='reference'"
    reject 'mismatch in cost_entries' "$db" check-text "$PGHOST/baseline.tsv"
    query -c "UPDATE gatewong.cost_entries SET amount=99 WHERE kind='reference'"
    query -c "UPDATE gatewong.cost_entries SET items='[1]' WHERE kind='purchase' AND seq=2"
    reject 'source report mismatch' "$db" check-text "$PGHOST/baseline.tsv"
    query -c "UPDATE gatewong.cost_entries SET items='[]' WHERE kind='purchase' AND seq=2"
    query -c "UPDATE gatewong.reservations SET state='released' WHERE seq=1"
    reject 'budget bucket spent or reserved mismatch' "$db" check-text
    query -c "UPDATE gatewong.reservations SET state='review' WHERE seq=1"
    "$db" check-text "$PGHOST/baseline.tsv" >/dev/null
    test "$(query -c "SELECT upstream_request_id FROM gatewong.attempts WHERE seq=2")" = vendor
    query -c "SELECT id,encode(secret_ciphertext,'hex'),encode(secret_nonce,'hex') FROM gatewong.channels" > "$PGHOST/rekeyed"
    fingerprint > "$PGHOST/converted"
    GW_CHANNEL_KEYS='{}' "$db" migrate-text legacy_reader >/dev/null
    fingerprint > "$PGHOST/repeated"
    cmp "$PGHOST/converted" "$PGHOST/repeated"
    test "$(query -c "INSERT INTO gatewong.providers(name) VALUES ('next') RETURNING id")" = PR0000000002
    test "$(query -c "SELECT nextval('gatewong.requests_id_seq')")" = 2
    export PGDATABASE=gw_text12
    "$db" migrate-text legacy_reader "$PGHOST/text12" >/dev/null
    query -f test/legacy-check.sql
    "$db" verify >/dev/null
    "$db" check-text "$PGHOST/text12.tsv" >/dev/null
    echo 'Text 012/013 migration, rollback, key rotation, ID mapping and repeat checks passed.'
    exit
fi

if [ "$1" = upgrade ]; then
    createdb gw_old
    export PGDATABASE=gw_old
    for file in priv/migrations/0*.sql; do
        case "$file" in */013_*) break ;; esac
        query -f "$file" >/dev/null
    done
    query -c "INSERT INTO gatewong.providers(name) VALUES ('legacy')"
    reject 'untracked schema' "$db" up
    reject 'schema mismatch' "$db" baseline 13
    "$db" backup "$PGHOST/legacy"
    createdb gw_legacy
    PGDATABASE=gw_legacy "$db" restore "$PGHOST/legacy" 12 >/dev/null
    "$db" baseline 12 >/dev/null
    "$db" status | grep pending
    query -c 'CREATE TABLE gatewong.drift(id text)'
    reject 'schema mismatch' "$db" up
    query -c 'DROP TABLE gatewong.drift'
    # Force the history write to fail after the ALTER TABLE.
    query -c 'ALTER TABLE gatewong.schema_migrations ADD CONSTRAINT injected CHECK (version < 13)'
    reject 'injected' "$db" up
    query -c 'ALTER TABLE gatewong.schema_migrations DROP CONSTRAINT injected'
    test "$(query -c "SELECT max(version) FROM gatewong.schema_migrations")" = 12
    test "$(query -c "SELECT count(*) FROM information_schema.columns WHERE table_schema='gatewong' AND table_name='attempts' AND column_name='upstream_request_id'")" = 0
    reject 'downgrade refused' "$db" up 11
    "$db" up >/dev/null &
    first=$!
    "$db" up >/dev/null
    wait "$first"
    test "$(query -c "SELECT id FROM gatewong.providers WHERE name='legacy'")" = PR0000000001
    test "$(query -c "SELECT count(*), count(*) FILTER (WHERE origin='baseline') FROM gatewong.schema_migrations")" = '14|12'
    query -c 'SELECT upstream_request_id FROM gatewong.attempts LIMIT 0'
    fingerprint > "$PGHOST/before"
    "$db" up >/dev/null
    fingerprint > "$PGHOST/after"
    cmp "$PGHOST/before" "$PGHOST/after"

    query -c 'DELETE FROM gatewong.schema_migrations WHERE version=14'
    reject 'schema mismatch' "$db" up

    copy=$PGHOST/copy
    mkdir -p "$copy/script" "$copy/priv"
    cp "$db" "$copy/script/"
    cp -R priv/db priv/migrations "$copy/priv/"
    sed '2i\
-- changed
' priv/migrations/001_snapshot.sql > "$copy/priv/migrations/001_snapshot.sql"
    reject 'migration checksum mismatch' "$copy/script/db.sh" up
    query -c "UPDATE gatewong.schema_migrations SET checksum=repeat('0',64) WHERE version=3"
    reject 'unknown or modified migration 3' "$db" verify
    query -c 'DELETE FROM gatewong.schema_migrations WHERE version=3'
    reject 'history contains gaps' "$db" up
    echo 'Legacy restore, baseline, concurrent upgrade, repeat and history checks passed.'
else
    dir=$PGHOST/backup
    fingerprint > "$PGHOST/source"
    "$db" backup "$dir"
    createdb gw_restored
    export PGDATABASE=gw_restored
    "$db" restore "$dir" >/dev/null
    "$db" verify >/dev/null
    reject 'restore requires empty' "$db" restore "$dir"
    echo corrupt >> "$dir/gatewong.dump"
    reject 'archive checksum mismatch' "$db" restore "$dir"
    fingerprint > "$PGHOST/restored"
    cmp "$PGHOST/source" "$PGHOST/restored"
    test "$(query -c "SELECT has_table_privilege('gatewong_test_reader','gatewong.requests','SELECT')")" = t
    test "$(query -c "SELECT has_table_privilege('gatewong_test_reader','gatewong.schema_migrations','UPDATE')")" = f
    echo "Restored data, migration history, sequences and grants match ($(wc -l < "$PGHOST/source") objects)."
fi
