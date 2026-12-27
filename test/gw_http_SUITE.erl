%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% HTTP 层 Common Test 用例：路由与探针行为，以及配置快照损坏后的自动恢复。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_http_SUITE).
-author("wangcw").

-include_lib("stdlib/include/assert.hrl").
-export([all/0, init_per_suite/1, end_per_suite/1]).
-export([http_routes/1, snapshot_recovery/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 返回本套件执行的用例列表。
%% @end
all() ->
    [http_routes, snapshot_recovery].

%% @doc
%% 套件初始化：启动 inets 与 gatewong，用随机端口监听，并记录基址。
%% 没有数据库时监听器同样能启动。
%% @end
init_per_suite(Config) ->
    {ok, _} = application:ensure_all_started(inets),
    application:load(gatewong),
    application:set_env(gatewong, http_port, 0),
    % 没有数据库时监听器同样能启动，因此这里清掉 PGHOST。
    os:unsetenv("PGHOST"),
    {ok, _} = application:ensure_all_started(gatewong),
    [{url, "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(gw_http_listener))} | Config].

%% @doc
%% 套件清理：停止应用并还原端口配置。
%% @end
end_per_suite(_Config) ->
    application:stop(gatewong),
    application:unset_env(gatewong, http_port),
    ok.

%% @doc
%% 校验健康与就绪探针、方法限制、静态资源托管与模型端点鉴权。
%% @end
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

%% @doc
%% 配置快照损坏后的恢复用例；没有 PostgreSQL 环境时跳过。
%% @end
snapshot_recovery(Config) ->
    case os:getenv("GW_TEST_PG_SOCKET") of
        false -> {skip, "Run script/test-pg.sh for the PostgreSQL case"};
        Socket -> test_pg(Socket, Config)
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 连上测试库，验证快照从空到加载、快照表消失后回到不可用、恢复后又重新可用。
%% @end
test_pg(Socket, Config) ->
    os:putenv("PGHOST", Socket),
    os:putenv("PGDATABASE", "gatewong_test"),
    os:putenv("PGUSER", "gatewong_test_reader"),
    os:putenv("PGSSLMODE", "disable"),
    Port = os:getenv("PGPORT"),
    {ok, Admin} = epgsql:connect(
        {local, filename:join(Socket, ".s.PGSQL." ++ Port)},
        "gatewong_migration",
        "",
        [{port, 0}, {database, "gatewong_test"}]
    ),
    try
        wait_snapshot({ok, 0, #{}}),
        {200, _, #{<<"status">> := <<"ready">>}} = json_get("/ready", Config),
        gw_pool_pressure:hold(
            [gw_db_pool, gw_settlement_pool, gw_admin_pool, gw_jobs_pool], fun() ->
                {ok, 1} = epgsql:squery(Admin, "UPDATE gatewong.snapshot SET version = 1"),
                wait_snapshot({ok, 1, #{}})
            end
        ),
        gw_pool_pressure:hold([gw_snapshot_pool], fun() ->
            busy = gw_db:snapshot(),
            gw_snapshot:wake(),
            _ = sys:get_state(gw_snapshot),
            {ok, 1, #{}} = gw_snapshot:current(),
            {200, _, _} = json_get("/ready", Config),
            wait_snapshot(unavailable),
            {503, _, _} = json_get("/ready", Config)
        end),
        gw_snapshot:wake(),
        wait_snapshot({ok, 1, #{}}),
        {ok, [], []} = epgsql:squery(
            Admin, "ALTER TABLE gatewong.snapshot RENAME TO offline_snapshot"
        ),
        try
            wait_snapshot(unavailable),
            {503, _, #{<<"status">> := <<"unavailable">>}} = json_get("/ready", Config)
        after
            {ok, [], []} = epgsql:squery(
                Admin, "ALTER TABLE gatewong.offline_snapshot RENAME TO snapshot"
            )
        end,
        wait_snapshot({ok, 1, #{}}),
        {200, _, _} = json_get("/ready", Config)
    after
        epgsql:close(Admin)
    end.

%% @doc
%% 等待快照达到期望值，默认最多重试 70 次。
%% @end
wait_snapshot(Expected) ->
    wait_snapshot(Expected, 70).

%% @doc
%% 轮询等待快照达到期望值；重试耗尽时断言失败并输出实际值。
%% @end
wait_snapshot(Expected, 0) ->
    ?assertEqual(Expected, gw_snapshot:current());
wait_snapshot(Expected, Attempts) ->
    case gw_snapshot:current() of
        Expected ->
            ok;
        _ ->
            timer:sleep(100),
            wait_snapshot(Expected, Attempts - 1)
    end.

%% @doc
%% 发 GET 请求并把响应体解码成 JSON。
%% @end
json_get(Path, Config) ->
    {Status, Headers, Body} = request(get, Path, Config),
    {Status, Headers, json:decode(Body)}.

%% @doc
%% 用 httpc 发一次请求，返回 {状态码, 响应头, 响应体}。
%% @end
request(Method, Path, Config) ->
    URL = proplists:get_value(url, Config) ++ Path,
    Request =
        case Method of
            post -> {URL, [], "text/plain", ""};
            _ -> {URL, []}
        end,
    {ok, {{_, Status, _}, Headers, Body}} =
        httpc:request(Method, Request, [{autoredirect, false}, {timeout, 5000}], [
            {body_format, binary}
        ]),
    {Status, Headers, Body}.
