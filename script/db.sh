#!/bin/sh
set -eu
umask 077
export LC_ALL=C
root=$(CDPATH= cd "$(dirname "$0")/.." && pwd)
sql=$root/priv/db
: "${PGHOST:?}" "${PGUSER:?}" "${PGDATABASE:?}"
if [ -n "${PG_BIN:-}" ]; then export PATH="$PG_BIN:$PATH"; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
fail() { echo "$*" >&2; exit 1; }
digest() {
    if command -v shasum >/dev/null; then shasum -a 256 < "$1"
    else sha256sum < "$1"; fi
}
action=${1:-}
arg=${2:-}
mode=$action
runtime=
call=
model=
delta=false
channel=
fingerprint=
ticket=
evidence=
writing=false
preflight=false
legacy=false
resume=false
finish=COMMIT
case "$mode:$#" in
    backup:2)
        [ ! -e "$arg" ] || fail "backup already exists"
        # A schema-only dump cannot restore a guard that lives in gw_cutover.
        pg_dump -Fc -n gatewong -f "$work/archive"
        pg_restore -l "$work/archive" > "$work/toc"
        if grep -Eq ' TRIGGER gatewong [a-z_]+ gw_cutover_stop ' "$work/toc"; then
            fail 'writes frozen: keep the pre-cutover backup; resume or roll back first'
        fi
        mkdir -- "$arg"
        mv "$work/archive" "$arg/gatewong.dump"
        digest "$arg/gatewong.dump" > "$arg/SHA256SUMS"
        exit ;;
    up:1|up:2|baseline:2|verify:1|status:1) ;;
    restore:2|restore:3|migrate-text:3)
        if [ "$mode" = migrate-text ]; then
            legacy=true
            runtime=$2
            arg=$3
            action=restore
        elif [ "$#" = 3 ]; then
            action=restore_baseline
        fi
        cp "$arg/gatewong.dump" "$work/archive"
        digest "$work/archive" > "$work/digest"
        cmp "$arg/SHA256SUMS" "$work/digest" || fail 'archive checksum mismatch'
        pg_restore --no-owner --exit-on-error -f "$work/archive.sql" "$work/archive"
        if [ "$action" = restore_baseline ]; then arg=$3; fi ;;
    check-delta:1|check-delta:2|review-delta:2|evidence-delta:6|confirm-delta:5|recover-delta:2|rollback-released:2)
        delta=true
        legacy=true
        if [ "$mode" = check-delta ] || [ "$mode" = review-delta ]; then
            if [ "$#" = 2 ] && [ -e "$arg" ]; then fail 'report already exists'; fi
        else
            writing=true
            if [ "$mode" = confirm-delta ] || [ "$mode" = evidence-delta ]; then
                channel=$3
                fingerprint=$4
                ticket=$5
                if [ "$mode" = evidence-delta ]; then
                    [ -f "$6" ] && [ -s "$6" ] || fail 'nonempty evidence file required'
                    evidence=$(digest "$6")
                    evidence=${evidence%% *}
                fi
            fi
            cp "$arg" "$work/expected"
        fi ;;
    cutover-text:3)
        legacy=true
        runtime=$2
        cp "$3" "$work/expected" ;;
    rollback-text:1|release-text:1|accept-text:3)
        resume=true
        if [ "$mode" != rollback-text ]; then legacy=true; fi
        if [ "$mode" = accept-text ]; then
            case "$2" in ''|*[!A-Za-z0-9_]*) fail 'invalid acceptance database' ;; esac
            [ "$2" != "$PGDATABASE" ] || fail 'acceptance requires a separate database'
            : "${GW_ACCEPT_TOKEN:?}" "${GW_EADM_TENANT:?}" "${3:?}"
            export GW_ACCEPT_DB="$2" GW_ACCEPT_ALIAS="$3" GW_ACCEPT_ROOT="$root"
        fi ;;
    verify-call:3)
        case "$2" in ''|*[!0-9]*) fail 'invalid request ID' ;; esac
        call=$2
        model=$3
        finish=ROLLBACK ;;
    cutover-status:1)
        exec psql -Xq -v ON_ERROR_STOP=1 -c 'SELECT target,phase,started_at,changed_at,accepted_alias,acceptance_request FROM gw_cutover.runs ORDER BY started_at DESC' ;;
    migrate-text:2)
        legacy=true
        runtime=$2 ;;
    rehearse-text:3)
        legacy=true
        runtime=$2
        scratch=$3
        case "$scratch" in ''|*[!A-Za-z0-9_]*) fail 'invalid rehearsal database name' ;; esac
        [ "$scratch" != "$PGDATABASE" ] || fail 'rehearsal requires a separate database'
        pg_dump -Fc -n gatewong -f "$work/archive"
        pg_restore --no-owner --exit-on-error -f "$work/archive.sql" "$work/archive"
        export PGDATABASE="$scratch"
        action=restore
        finish=ROLLBACK ;;
    preflight-text:1|preflight-text:2)
        preflight=true
        legacy=true
        finish=ROLLBACK ;;
    check-text:1|check-text:2)
        legacy=true
        finish=ROLLBACK ;;
    *) fail 'usage: db.sh status | verify | baseline N | up [N] | backup DIR | restore DIR [baseline_N] | migrate-text RUNTIME [BACKUP_DIR] | preflight-text [REPORT] | rehearse-text RUNTIME SCRATCH_DB | check-text [REPORT] | cutover-text RUNTIME REPORT | cutover-status | accept-text SCRATCH_DB ALIAS | release-text | rollback-text | verify-call REQUEST_ID ALIAS | check-delta [REPORT] | review-delta REPORT | evidence-delta REPORT CHANNEL FINGERPRINT REFERENCE FILE | confirm-delta REPORT CHANNEL FINGERPRINT TICKET | recover-delta REPORT | rollback-released REPORT' ;;
esac
if [ "$legacy" = true ]; then
    export ERL_CRASH_DUMP=/dev/null
    export GW_REKEY_SCRIPT="$root/script/rekey.escript" GW_REKEY_BEAMS="$root/_build/default/lib/gatewong/ebin"
    [ -r "$GW_REKEY_BEAMS/gw_upstream.beam" ] || fail 'run rebar3 compile first'
    case "$mode" in
        migrate-text|rehearse-text|cutover-text) [ -n "$runtime" ] || fail 'missing runtime role' ;;
        check-text) if [ "$#" = 2 ]; then cp "$arg" "$work/expected"; fi ;;
        preflight-text) if [ "$#" = 2 ] && [ -e "$arg" ]; then fail 'report already exists'; fi ;;
    esac
fi

# Hash and execute the same private copies.
latest=0
for path in "$root"/priv/migrations/*.sql; do
    name=${path##*/}
    latest=$((latest+1))
    printf '%s\n' "$name" | grep -Eq "^$(printf '%03d' "$latest")_[a-z0-9_]+\.sql$" || fail "invalid migration: $name"
    cp "$path" "$work/$name"
    hash=$(digest "$work/$name")
    hash=${hash%% *}
    printf '%s  %s\n' "$hash" "$name" >> "$work/SHA256SUMS"
    printf "INSERT INTO manifest VALUES (%d,'%s','%s');\n" "$latest" "$name" "$hash" >> "$work/files.sql"
    [ "$(head -1 "$work/$name")" = 'BEGIN;' ] && [ "$(tail -1 "$work/$name")" = 'COMMIT;' ] || fail "invalid transaction: $name"
done
cmp "$root/priv/migrations/SHA256SUMS" "$work/SHA256SUMS" || fail 'migration checksum mismatch'
target=$latest
if [ "$action" = baseline ] || [ "$action" = restore_baseline ] || { [ "$action" = up ] && [ "$#" = 2 ]; }; then
    printf '%s\n' "$arg" | grep -Eq '^[0-9]{1,3}$' && [ "$arg" -gt 0 ] && [ "$arg" -le "$latest" ] || fail 'invalid version'
    target=$(echo "$arg" | sed 's/^0*//')
fi

# Rebuild only in a disposable namespace. compare.sql rolls back the savepoint.
compare_schema() {
    echo 'SAVEPOINT expected_schema; CREATE SCHEMA gw_expected;'
    n=0
    for file in "$work"/[0-9]*.sql; do
        n=$((n+1))
        printf '%s\n' "SELECT EXISTS (SELECT FROM gatewong.schema_migrations WHERE version=$n) AS included \gset" '\if :included'
        sed '1d;$d;s/gatewong\./gw_expected./g;s/gatewong;/gw_expected;/g' "$file"
        printf '%s\n' '\endif'
    done
    cat "$sql/compare.sql"
}

expected_text_schema() {
    sed 's/gatewong\./gw_expected./g;s/gatewong;/gw_expected;/g' "$sql/legacy/schema.sql"
    printf '%s\n' '\if :protocols'
    sed 's/gatewong\./gw_expected./g' "$sql/legacy/protocols.sql"
    printf '%s\n' '\endif'
}

# The same normalized business report is used before and after replay.
generate_delta() {
    cat "$sql/delta/start.sql" "$sql/validate.sql"
    if [ "$writing" = true ]; then
        cat "$sql/cutover/offline.sql" "$sql/cutover/quiescent.sql"
    fi
    compare_schema
    echo "SELECT EXISTS (SELECT FROM pg_attribute WHERE attrelid='gw_old.attempts'::regclass AND attname='upstream_request_id' AND NOT attisdropped) AS protocols \gset"
    echo 'SAVEPOINT expected_schema; CREATE SCHEMA gw_expected;'
    expected_text_schema
    sed "s/gw_objects('gatewong')/gw_objects('gw_old')/" "$sql/compare.sql"
    cat "$sql/legacy/audit.sql"
    printf '%s\n' '\set converted true'
    sed 's/gatewong\.legacy_ids/pg_temp.delta_ids/g' "$sql/legacy/integrity.sql" "$sql/legacy/report.sql"
    cat "$sql/delta/inspect.sql" "$sql/delta/config.sql" "$sql/delta/edits.sql" "$sql/delta/keys.sql" "$sql/delta/review.sql"
    if [ "$mode" != review-delta ] && [ "$mode" != confirm-delta ] && [ "$mode" != evidence-delta ]; then
        cat "$sql/delta/require-review.sql"
    fi
    if [ "$mode" = check-delta ] || [ "$mode" = review-delta ]; then
        printf '%s\n' "\copy (SELECT * FROM delta_report ORDER BY tbl COLLATE \"C\") TO 'report.tsv'" 'ROLLBACK;'
        return
    fi
    cat "$sql/delta/authorize.sql"
    if [ "$mode" = evidence-delta ]; then
        cat "$sql/delta/evidence.sql"
    elif [ "$mode" = confirm-delta ]; then
        cat "$sql/delta/confirm.sql"
    elif [ "$mode" = recover-delta ]; then
        printf '%s\n' '\if :pending'
        # 012 has no vendor request number. Upgrade only when data needs this field.
        printf '%s\n' "SELECT NOT :'protocols'::boolean AND (EXISTS (SELECT FROM gatewong.attempts WHERE upstream_request_id IS NOT NULL) OR EXISTS (SELECT FROM gatewong.channels WHERE protocol<>'openai_compatible')) AS upgrade_protocols \gset" '\if :upgrade_protocols'
        sed 's/gatewong\./gw_old./g' "$sql/legacy/protocols.sql"
        printf '%s\n' '\endif'
        cat "$sql/delta/replay.sql"
        printf '%s\n' '\endif'
        cat "$sql/delta/checkpoint.sql" "$sql/delta/mappings.sql" "$sql/delta/seals.sql" "$sql/delta/consume.sql"
    else
        cat "$sql/delta/return.sql" "$sql/delta/mappings.sql" "$sql/cutover/rollback.sql"
        echo 'SELECT gatewong.refresh_catalog();'
    fi
    echo 'COMMIT;'
}

# DDL and history share one transaction and a single migration lock.
generate() {
    if [ "$legacy" = true ]; then printf '%s\n' '\set VERBOSITY terse'; fi
    case "$mode" in
        preflight-text|check-text|verify-call|check-delta|review-delta) echo 'BEGIN ISOLATION LEVEL REPEATABLE READ;' ;;
        *) echo 'BEGIN;' ;;
    esac
    cat <<'SQL'
SET LOCAL lock_timeout='5s';
SET LOCAL client_min_messages=warning;
SET LOCAL search_path=pg_catalog,pg_temp;
SELECT pg_advisory_xact_lock(173522,16);
CREATE TEMP TABLE manifest(version integer PRIMARY KEY, filename text, checksum text) ON COMMIT DROP;
SQL
    cat "$work/files.sql"
    case "$action" in
        restore|restore_baseline)
            cat <<'SQL'
DO $$ BEGIN
    IF to_regnamespace('gatewong') IS NOT NULL THEN RAISE EXCEPTION 'restore requires empty target schema'; END IF;
END $$;
SQL
            cat "$work/archive.sql"
            echo 'SET LOCAL search_path=pg_catalog,pg_temp;' ;;
    esac
    if [ "$delta" = true ]; then
        generate_delta
        return
    fi
    if [ "$resume" = true ]; then
        cat "$sql/cutover/resume.sql" "$sql/cutover/offline.sql"
        if [ "$mode" = rollback-text ]; then
            cat "$sql/cutover/rollback.sql"
            echo 'COMMIT;'
            return
        fi
    fi
    if [ "$legacy" = true ]; then cat "$sql/legacy/audit.sql"; fi
    if [ "$legacy" = true ] && [ "$resume" = false ] && [ "$mode" != check-text ]; then
        if [ "$mode" != migrate-text ]; then
            echo "DO \$\$ BEGIN IF to_regclass('gatewong.schema_migrations') IS NOT NULL THEN RAISE EXCEPTION 'expected untracked text schema'; END IF; END \$\$;"
        fi
        printf '%s\n' "SELECT to_regclass('gatewong.schema_migrations') IS NULL AS convert \gset" '\if :convert'
        cat "$sql/legacy/prepare.sql"
        echo "SELECT CASE WHEN :'protocols'::boolean THEN '013' ELSE '012' END AS text_schema;"
        expected_text_schema
        cat "$sql/compare.sql"
        printf '%s\n' '\set converted false'
        cat "$sql/legacy/integrity.sql" "$sql/legacy/report.sql"
        if [ "$preflight" = true ]; then
            printf '%s\n' '\endif'
            export_report
            return
        fi
        if [ "$mode" = cutover-text ]; then
            cat "$sql/cutover/quiescent.sql" "$sql/cutover/drain.sql" "$sql/cutover/offline.sql"
        fi
        echo 'ALTER TABLE report RENAME TO source_report;'
        echo 'ALTER SCHEMA gatewong RENAME TO gw_old;'
        printf '%s\n' '\endif'
        action=up
    fi
    case "$action" in
        baseline|restore_baseline)
            cat <<'SQL'
DO $$ BEGIN
    IF to_regnamespace('gatewong') IS NULL OR to_regclass('gatewong.schema_migrations') IS NOT NULL THEN
        RAISE EXCEPTION 'baseline requires an existing untracked schema';
    END IF;
END $$;
SQL
            cat "$sql/history.sql"
            echo "INSERT INTO gatewong.schema_migrations(version,filename,checksum,origin) SELECT *, 'baseline' FROM manifest WHERE version <= $target;" ;;
        up)
            cat <<'SQL'
DO $$ BEGIN
    IF to_regnamespace('gatewong') IS NOT NULL AND to_regclass('gatewong.schema_migrations') IS NULL THEN
        RAISE EXCEPTION 'untracked schema: backup and run baseline N first';
    END IF;
END $$;
SQL
            cat "$sql/history.sql" ;;
    esac
    cat "$sql/validate.sql"
    if [ "$action" = up ]; then
        cat <<SQL
DO \$\$ BEGIN
    IF EXISTS (SELECT FROM gatewong.schema_migrations WHERE version > $target) THEN
        RAISE EXCEPTION 'downgrade refused';
    END IF;
END \$\$;
SQL
        compare_schema
        n=0
        for file in "$work"/[0-9]*.sql; do
            n=$((n+1))
            if [ "$n" -gt "$target" ]; then break; fi
            printf '%s\n' "SELECT NOT EXISTS (SELECT FROM gatewong.schema_migrations WHERE version=$n) AS apply \gset" '\if :apply'
            sed '1d;$d' "$file"
            echo "INSERT INTO gatewong.schema_migrations(version,filename,checksum,origin) SELECT *, 'upgrade' FROM manifest WHERE version=$n;"
            printf '%s\n' '\endif'
        done
    fi
    if [ "$legacy" = true ] && [ "$resume" = false ] && [ "$mode" != check-text ]; then
        printf '%s\n' '\if :convert'
        cat "$sql/legacy/map.sql" "$sql/legacy/convert.sql"
        printf '%s\n' '\set converted true'
        cat "$sql/legacy/integrity.sql" "$sql/legacy/report.sql" "$sql/legacy/finish.sql"
        if [ "$mode" != cutover-text ]; then
            cat "$sql/legacy/discard.sql" "$sql/grants.sql"
        fi
        printf '%s\n' '\endif'
    fi
    if [ "$action" != status ]; then compare_schema; fi
    if [ "$mode" = verify-call ]; then
        printf '%s\n' '\set converted false'
        cat "$sql/legacy/integrity.sql" "$sql/cutover/receipt.sql"
        echo 'SELECT * FROM verified; ROLLBACK;'
        return
    fi
    if [ "$mode" = cutover-text ]; then cat "$sql/cutover/freeze.sql" "$sql/delta/seals.sql"; fi
    if [ "$resume" = true ]; then
        printf '%s\n' '\set converted true'
        cat "$sql/legacy/integrity.sql" "$sql/legacy/report.sql" "$sql/cutover/check.sql" "$sql/legacy/check-keys.sql"
        if [ "$mode" = accept-text ]; then
            cat "$sql/cutover/accept.sql"
        else
            cat "$sql/cutover/release.sql" "$sql/grants.sql"
        fi
    fi
    if [ "$mode" = check-text ]; then
        echo 'SELECT count(*) AS mapped_ids FROM gatewong.legacy_ids;'
        printf '%s\n' '\set converted true'
        cat "$sql/legacy/integrity.sql" "$sql/legacy/report.sql"
        export_report
        return
    fi
    cat <<'SQL'
SELECT m.version,m.filename,coalesce(h.origin,'pending') AS state,h.applied_at
FROM manifest m LEFT JOIN gatewong.schema_migrations h USING(version) ORDER BY version;
SQL
    echo "$finish;"
}

export_report() {
    cat "$sql/legacy/check-keys.sql"
    cat <<'SQL'
SELECT tbl,rows FROM report ORDER BY tbl;
\copy (SELECT tbl,rows,digest FROM report ORDER BY tbl COLLATE "C") TO 'report.tsv'
ROLLBACK;
SQL
}
generate > "$work/run.sql"
(
    if [ "$legacy" = true ]; then cd "$work"; fi
    psql -Xq -v ON_ERROR_STOP=1 -v channel="$channel" -v fingerprint="$fingerprint" -v ticket="$ticket" -v evidence="$evidence" -v writing="$writing" -v preflight="$preflight" -v runtime="$runtime" -v call="$call" -v model="$model" -f "$work/run.sql"
)
case "$mode" in
    review-delta)
        (set -C; cat "$work/report.tsv" > "$arg")
        echo 'Review snapshot exported. No decisions recorded.' ;;
    evidence-delta) echo 'Evidence registered. Review the new fingerprint before confirmation.' ;;
    confirm-delta) echo 'Channel confirmed. No business data changed.' ;;
    check-delta)
        if [ "$#" = 2 ]; then (set -C; cat "$work/report.tsv" > "$arg"); fi
        echo 'Delta checked. Live data unchanged.' ;;
    recover-delta) echo 'Delta recovered and verified. Live schema unchanged.' ;;
    rollback-released) echo 'Text schema restored with recovered calls. Current layout quarantined.' ;;
    cutover-text) echo 'Cutover committed. Both schemas are write-protected.' ;;
    accept-text) echo 'Business acceptance passed. Writes remain frozen.' ;;
    rollback-text) echo 'Legacy schema restored. Rejected schema remains quarantined.' ;;
    release-text) echo 'Writes released. Direct rollback is disabled. Check and recover deltas before returning.' ;;
    preflight-text)
        if [ "$#" = 2 ]; then (set -C; cat "$work/report.tsv" > "$arg"); fi
        echo 'Legacy preflight passed.' ;;
    rehearse-text) echo 'Rehearsal passed. Scratch transaction rolled back.' ;;
    check-text)
        if [ "$#" = 2 ]; then
            if ! cmp -s "$work/expected" "$work/report.tsv"; then
                awk 'FILENAME==ARGV[1] {src[$1]=$0; next}
                     src[$1]!=$0 {print "mismatch in " $1}' "$work/expected" "$work/report.tsv" >&2
                fail 'source report mismatch'
            fi
            echo 'Source report matches.'
        else
            echo 'Internal checks passed. No source report supplied.'
        fi ;;
esac
