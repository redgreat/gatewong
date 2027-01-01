#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

case "${1:-}" in
    --browser) ./script/build-web.sh ;;
    "") ;;
    *) echo "usage: $0 [--browser]" >&2; exit 2 ;;
esac

pg_bin=${PG_BIN:-$(pg_config --bindir)}
pg_data=$(mktemp -d "${TMPDIR:-/tmp}/gatewong-pg.XXXXXX")
# Keep the Unix socket path short on macOS.
pg_socket=$(mktemp -d /tmp/gw-pg.XXXXXX)
cleanup() {
    "$pg_bin/pg_ctl" -D "$pg_data" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$pg_data" "$pg_socket"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

unset GW_BROWSER_SCRIPT PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
PGPORT=55439
"$pg_bin/initdb" -D "$pg_data" -A trust -U gatewong_migration --no-locale >/dev/null
"$pg_bin/pg_ctl" -D "$pg_data" -l "$pg_data/server.log" -w start \
    -o "-h '' -p $PGPORT -k '$pg_socket'"
"$pg_bin/createdb" -h "$pg_socket" -p "$PGPORT" -U gatewong_migration gatewong_test
export PGHOST="$pg_socket" PGPORT PGUSER=gatewong_migration PGDATABASE=gatewong_test PGSSLMODE=disable PG_BIN="$pg_bin"
export PATH="$pg_bin:$PATH"
rebar3 compile
if [ "${1:-}" != --browser ]; then
    sh test/db-upgrade.sh text
    sh test/db-upgrade.sh cutover
fi
./script/db.sh up
if [ "${1:-}" != --browser ]; then
    sh test/db-upgrade.sh upgrade
fi
"$pg_bin/psql" -X -v ON_ERROR_STOP=1 -h "$pg_socket" -p "$PGPORT" \
    -U gatewong_migration -d gatewong_test <<'SQL'
CREATE ROLE gatewong_test_reader LOGIN;
\set runtime gatewong_test_reader
\i priv/db/grants.sql
SQL

"$pg_bin/psql" -X -v ON_ERROR_STOP=1 -h "$pg_socket" -p "$PGPORT" \
    -U gatewong_migration -d gatewong_test -f test/eadm_fixture.sql

export GW_TEST_PG_SOCKET="$pg_socket" PGPORT
if [ "${1:-}" = --browser ]; then
    export GW_BROWSER_SCRIPT="$PWD/web/test/live.mjs"
    rebar3 ct
    exit 0
fi
rebar3 ct

# Independent VMs and pools contend for a single tenant/day on the same PG socket.
export PGHOST="$pg_socket" PGUSER=gatewong_test_reader PGDATABASE=gatewong_test PGSSLMODE=disable
claim_from_instance() {
    GW_WORKER="$1" erl +S 2:2 -noshell -pa _build/test/lib/*/ebin -eval '
        application:load(gatewong),
        application:set_env(gatewong,http_port,0),
        application:set_env(gatewong,jobs_enabled,false),
        {ok,_} = application:ensure_all_started(gatewong),
        Tenant = <<"et0000000099">>,
        {ok,0} = gw_jobs:schedule(Tenant),
        Dir = os:getenv("GW_TEST_PG_SOCKET"),
        Marker = fun(Name) -> filename:join(Dir,Name) end,
        ok = file:write_file(Marker(os:getenv("GW_WORKER")),<<>>),
        Wait = fun Loop(0) -> error(barrier_timeout);
                   Loop(N) ->
                       case filelib:is_file(Marker("one")) andalso filelib:is_file(Marker("two")) of
                           true -> ok;
                           false -> timer:sleep(10), Loop(N-1)
                       end
               end,
        ok = Wait(1000),
        case gw_jobs:claim(Tenant) of
            {ok,Job} -> <<"done">> = gw_jobs:execute(Job);
            empty -> ok
        end,
        halt().'
}
claim_from_instance one &
one=$!
claim_from_instance two &
two=$!
wait "$one"
wait "$two"
result=$("$pg_bin/psql" -XAt -v ON_ERROR_STOP=1 -c "
    SELECT count(*),sum(j.attempts),count(d.report_day)
    FROM gatewong.jobs j LEFT JOIN gatewong.daily_reports d USING(tenant_id,report_day)
    WHERE j.tenant_id='et0000000099' AND j.state='done'")
test "$result" = '1|1|1'
echo 'Two independent BEAM instances: one claim, one daily report.'
export PGUSER=gatewong_migration
sh test/db-upgrade.sh restore
