#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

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

PGPORT=55439
"$pg_bin/initdb" -D "$pg_data" -A trust -U gatewong_migration --no-locale >/dev/null
"$pg_bin/pg_ctl" -D "$pg_data" -l "$pg_data/server.log" -w start \
    -o "-h '' -p $PGPORT -k '$pg_socket'"
"$pg_bin/createdb" -h "$pg_socket" -p "$PGPORT" -U gatewong_migration gatewong_test
"$pg_bin/psql" -X -v ON_ERROR_STOP=1 -h "$pg_socket" -p "$PGPORT" \
    -U gatewong_migration -d gatewong_test -f priv/migrations/001_snapshot.sql \
    -f priv/migrations/002_admin_sessions.sql \
    -f priv/migrations/003_catalog.sql \
    -f priv/migrations/004_api_keys.sql \
    -f priv/migrations/005_calls.sql \
    -f priv/migrations/006_pricing.sql \
    -f priv/migrations/007_routing.sql \
    -f priv/migrations/008_limits.sql \
    -f priv/migrations/009_reconciliation.sql \
    -f priv/migrations/010_operations.sql \
    -f priv/migrations/011_jobs.sql \
    -f priv/migrations/012_recovery.sql \
    -f priv/migrations/013_protocols.sql
"$pg_bin/psql" -X -v ON_ERROR_STOP=1 -h "$pg_socket" -p "$PGPORT" \
    -U gatewong_migration -d gatewong_test <<'SQL'
CREATE ROLE gatewong_test_reader LOGIN;
GRANT USAGE ON SCHEMA gatewong TO gatewong_test_reader;
GRANT USAGE, SELECT ON SEQUENCE gatewong.pr, gatewong.ch, gatewong.cm, gatewong.al,
    gatewong.ak, gatewong.pp, gatewong.pv TO gatewong_test_reader;
GRANT SELECT, UPDATE ON gatewong.snapshot TO gatewong_test_reader;
GRANT SELECT, INSERT ON gatewong.providers, gatewong.channel_models, gatewong.alias_revisions
    TO gatewong_test_reader;
GRANT SELECT, INSERT, UPDATE ON gatewong.aliases TO gatewong_test_reader;
GRANT SELECT, INSERT, DELETE ON gatewong.routes TO gatewong_test_reader;
GRANT SELECT, INSERT, UPDATE, DELETE ON gatewong.channels TO gatewong_test_reader;
GRANT SELECT ON gatewong.channel_details, gatewong.draft_candidates, gatewong.live_candidates
    TO gatewong_test_reader;
GRANT SELECT, INSERT, UPDATE ON gatewong.api_keys TO gatewong_test_reader;
GRANT SELECT, INSERT, DELETE ON gatewong.key_aliases TO gatewong_test_reader;
GRANT SELECT ON gatewong.key_details TO gatewong_test_reader;
GRANT SELECT, INSERT, UPDATE ON gatewong.requests, gatewong.attempts TO gatewong_test_reader;
GRANT SELECT, INSERT ON gatewong.price_policies, gatewong.price_versions, gatewong.price_periods,
    gatewong.cost_entries TO gatewong_test_reader;
GRANT SELECT, INSERT ON gatewong.corrections TO gatewong_test_reader;
GRANT SELECT, INSERT ON gatewong.statement_lines TO gatewong_test_reader;
GRANT SELECT ON gatewong.repair_queue TO gatewong_test_reader;
GRANT DELETE ON gatewong.jobs TO gatewong_test_reader;
GRANT SELECT, INSERT, UPDATE ON gatewong.jobs, gatewong.daily_reports TO gatewong_test_reader;
GRANT SELECT ON gatewong.operation_attempts, gatewong.reconciliation, gatewong.reviewed_costs, gatewong.cost_details TO gatewong_test_reader;
GRANT UPDATE(price_policy_id, capabilities) ON gatewong.channel_models TO gatewong_test_reader;
GRANT SELECT, INSERT, UPDATE ON gatewong.key_limits, gatewong.budget_rules,
    gatewong.budget_buckets, gatewong.reservations TO gatewong_test_reader;
GRANT SELECT ON gatewong.budget_status TO gatewong_test_reader;
GRANT INSERT ON gatewong.admin_audit TO gatewong_test_reader;
SQL

"$pg_bin/psql" -X -v ON_ERROR_STOP=1 -h "$pg_socket" -p "$PGPORT" \
    -U gatewong_migration -d gatewong_test -f test/eadm_fixture.sql

export GW_TEST_PG_SOCKET="$pg_socket" PGPORT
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
