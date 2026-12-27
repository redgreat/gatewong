-module(gw_http_SUITE).
-include_lib("stdlib/include/assert.hrl").
-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([http_routes/1, snapshot_recovery/1]).

all() ->
    [http_routes, snapshot_recovery].

init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(inets),
    application:load(gatewong),
    application:set_env(gatewong, http_port, 0),
    % The listener can start even when a database is absent.
    os:unsetenv("PGHOST"),
    {ok, _} = application:ensure_all_started(gatewong),
    [{url, "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(gw_http_listener))} | Config].

end_per_suite(_Config) ->
    application:stop(gatewong),
    application:unset_env(gatewong, http_port),
    ok.

http_routes(Config) ->
    {200, _, #{<<"status">> := <<"ok">>}} = json_get("/health", Config),
    {503, ReadyHeaders, #{<<"status">> := <<"unavailable">>}} = json_get("/ready", Config),
    ?assertEqual("no-store", proplists:get_value("cache-control", ReadyHeaders)),
    {405, MethodHeaders, _} = request(post, "/ready", Config),
    ?assertEqual("GET, HEAD", proplists:get_value("allow", MethodHeaders)),
    {200, _, Html} = request(get, "/admin", Config),
    {200, _, Html} = request(get, "/admin/", Config),
    ?assertNotEqual(nomatch, binary:match(Html, <<"GateWong">>)),
    {match, [Bundle]} = re:run(Html, <<"src=\"(/admin/assets/[^\"]+)\"">>, [{capture, [1], list}]),
    {200, _, _} = request(get, Bundle, Config),
    {401, _, _} = request(get, "/v1/models", Config).

snapshot_recovery(Config) ->
    case os:getenv("GW_TEST_PG_SOCKET") of
        false -> {skip, "Run script/test-pg.sh for the PostgreSQL case"};
        Socket -> test_pg(Socket, Config)
    end.

test_pg(Socket, Config) ->
    os:putenv("PGHOST", Socket),
    os:putenv("PGDATABASE", "gatewong_test"),
    os:putenv("PGUSER", "gatewong_test_reader"),
    os:putenv("PGSSLMODE", "disable"),
    Port = os:getenv("PGPORT"),
    {ok, Admin} = epgsql:connect({local, filename:join(Socket, ".s.PGSQL." ++ Port)},
        "gatewong_migration", "", [{port, 0}, {database, "gatewong_test"}]),
    try
        wait_snapshot({ok, 0, #{}}),
        {200, _, #{<<"status">> := <<"ready">>}} = json_get("/ready", Config),
        {ok, 1} = epgsql:squery(Admin, "UPDATE gatewong.snapshot SET version = 1"),
        wait_snapshot({ok, 1, #{}}),
        {ok, [], []} = epgsql:squery(Admin, "ALTER TABLE gatewong.snapshot RENAME TO offline_snapshot"),
        try
            wait_snapshot(unavailable),
            {503, _, #{<<"status">> := <<"unavailable">>}} = json_get("/ready", Config)
        after
            {ok, [], []} = epgsql:squery(Admin, "ALTER TABLE gatewong.offline_snapshot RENAME TO snapshot")
        end,
        wait_snapshot({ok, 1, #{}}),
        {200, _, _} = json_get("/ready", Config)
    after
        epgsql:close(Admin)
    end.

wait_snapshot(Expected) ->
    wait_snapshot(Expected, 70).

wait_snapshot(Expected, 0) ->
    ?assertEqual(Expected, gw_snapshot:current());
wait_snapshot(Expected, Attempts) ->
    case gw_snapshot:current() of
        Expected -> ok;
        _ -> timer:sleep(100), wait_snapshot(Expected, Attempts - 1)
    end.

json_get(Path, Config) ->
    {Status, Headers, Body} = request(get, Path, Config),
    {Status, Headers, json:decode(Body)}.

request(Method, Path, Config) ->
    URL = proplists:get_value(url, Config) ++ Path,
    Request = case Method of
        post -> {URL, [], "text/plain", ""};
        _ -> {URL, []}
    end,
    {ok, {{_, Status, _}, Headers, Body}} =
        httpc:request(Method, Request, [{autoredirect, false}, {timeout, 5000}], [{body_format, binary}]),
    {Status, Headers, Body}.
