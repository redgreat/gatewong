%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 管理台 Common Test 套件：登录态、目录生命周期、限流计费与故障恢复的端到端验证。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_admin_SUITE).
-author("wangcw").
-include_lib("stdlib/include/assert.hrl").

%%%===================================================================
%%% 导出

%%%===================================================================

-export([
    all/0,
    init_per_suite/1,
    end_per_suite/1,
    login_and_session/1,
    catalog_lifecycle/1,
    browser_lifecycle/1,
    init/2
]).

%%%===================================================================
%%% 宏定义

%%%===================================================================

%% 「你好」的 UTF-8 字节。用字节写法是因为二进制字面量会截断码点。
-define(NATIVE_TEXT, <<16#E4, 16#BD, 16#A0, 16#E5, 16#A5, 16#BD>>).

%%====================================================================
%% API 函数

%%====================================================================

%% @doc
%% 返回本套件执行的用例列表。
%% @end
all() ->
    case os:getenv("GW_BROWSER_SCRIPT") of
        false -> [catalog_lifecycle, login_and_session];
        _ -> [browser_lifecycle]
    end.

%% @doc
%% 套件初始化：没有 PostgreSQL 环境时跳过，否则启动测试夹具。
%% @end
init_per_suite(Config) ->
    case os:getenv("GW_TEST_PG_SOCKET") of
        false -> {skip, "Run script/test-pg.sh for the PostgreSQL case"};
        Socket -> start_fixture(Socket, Config)
    end.

%%====================================================================
%% 内部函数

%%====================================================================

%% @doc
%% 启动测试夹具：设置身份与密钥环境变量、以随机端口启动应用与 httpc 探针 profile。
%% @end
start_fixture(Socket, Config) ->
    Vars = [
        {"PGHOST", Socket},
        {"PGDATABASE", "gatewong_test"},
        {"PGUSER", "gatewong_test_reader"},
        {"PGSSLMODE", "disable"},
        {"GW_EADM_TENANT", "et0000000001"},
        {"GW_EADM_SCHEMA", "eadm_fixture"},
        {"GW_EADM_ADMIN_ROLES", "er0000000001"},
        {"GW_EADM_READONLY_ROLES", "er0000000002"}
    ],
    Saved = [{Key, os:getenv(Key)} || {Key, _} <- [{"GW_EADM_SECRET_KEY", ""} | Vars]],
    lists:foreach(fun({Key, Value}) -> os:putenv(Key, Value) end, Vars),
    os:unsetenv("GW_EADM_SECRET_KEY"),
    application:load(gatewong),
    application:set_env(gatewong, jobs_enabled, false),
    application:set_env(gatewong, http_port, 0),
    {ok, _} = application:ensure_all_started(inets),
    {ok, _} = inets:start(httpc, [{profile, gw_catalog_probe}]),
    {ok, _} = application:ensure_all_started(gatewong),
    Port = integer_to_list(ranch:get_port(gw_http_listener)),
    [{url, "http://127.0.0.1:" ++ Port ++ "/api/admin/"}, {saved, Saved} | Config].

%%====================================================================
%% API 函数

%%====================================================================

%% @doc
%% 套件清理：停掉 httpc profile 与应用，还原所有被改动的环境变量。
%% @end
end_per_suite(Config) ->
    inets:stop(httpc, gw_catalog_probe),
    application:stop(gatewong),
    application:unset_env(gatewong, jobs_enabled),
    application:unset_env(gatewong, http_port),
    lists:foreach(
        fun
            ({Key, false}) -> os:unsetenv(Key);
            ({Key, Value}) -> os:putenv(Key, Value)
        end,
        proplists:get_value(saved, Config)
    ),
    ok.

%%====================================================================
%% 测试用例

%%====================================================================

%% @doc
%% 登录与会话用例：覆盖未认证、密钥缺失、跨租户、重复登录名、未映射角色、Cookie 属性与 CSRF。
%% @end
login_and_session(Config) ->
    {401, _, _} = request(get, "session", [], <<>>, Config),
    {503, _, _} = login(<<"alice">>, <<"test-password">>, Config),
    os:putenv("GW_EADM_SECRET_KEY", "fixture-secret"),
    {401, _, _} = login(<<"alice">>, <<"other-tenant">>, Config),
    {401, _, _} = login(<<"duplicate">>, <<"test-password">>, Config),
    {403, _, _} = login(<<"unmapped">>, <<"test-password">>, Config),
    {200, Headers, #{
        <<"role">> := <<"admin">>,
        <<"id">> := <<"eu0000000001">>,
        <<"csrf_token">> := CSRF
    }} = login(<<"alice">>, <<"test-password">>, Config),
    SetCookie = proplists:get_value("set-cookie", Headers),
    lists:foreach(
        fun(Flag) -> ?assert(string:str(SetCookie, Flag) > 0) end,
        ["__Host-gw_session=", "Secure", "HttpOnly", "SameSite=Strict", "Path=/"]
    ),
    Session = session_headers(SetCookie),
    {200, _, #{<<"role">> := <<"admin">>}} = request(get, "session", Session, <<>>, Config),
    {403, _, _} = request(post, "logout", Session, <<>>, Config),
    InvalidCSRF = lists:duplicate(43, $!),
    {403, _, _} = request(post, "logout", [{"x-csrf-token", InvalidCSRF} | Session], <<>>, Config),
    {200, _, _} = request(get, "session", Session, <<>>, Config),
    {200, SecondHeaders, _} = login(<<"alice">>, <<"test-password">>, Config),
    SecondSession = session_headers(proplists:get_value("set-cookie", SecondHeaders)),
    with_database(fun(Admin) ->
        verify_expiry(Admin, SecondSession, Config),
        verify_role_changes(Admin, Session, Config)
    end),
    {200, _, _} = request(
        post, "logout", [{"x-csrf-token", binary_to_list(CSRF)} | Session], <<>>, Config
    ),
    {401, _, _} = request(
        post, "logout", [{"x-csrf-token", binary_to_list(CSRF)} | Session], <<>>, Config
    ),
    {401, _, _} = request(get, "session", Session, <<>>, Config).

%%====================================================================
%% 内部函数

%%====================================================================

%% @doc
%% 从 set-cookie 头里取出 Cookie 并包装成请求头列表。
%% @end
session_headers(SetCookie) ->
    [Cookie | _] = string:split(SetCookie, ";", all),
    [{"cookie", Cookie}].

%% @doc
%% 把会话有效期改成已过期，验证会话随即失效。
%% @end
verify_expiry(Admin, [{"cookie", Cookie}] = Session, Config) ->
    ["__Host-gw_session", Token] = string:split(Cookie, "="),
    Digest = crypto:hash(sha256, Token),
    {ok, 1} = epgsql:equery(
        Admin,
        "UPDATE gatewong.admin_sessions SET expires_at = now() WHERE token_digest = $1",
        [Digest]
    ),
    {401, _, _} = request(get, "session", Session, <<>>, Config).

%% @doc
%% 以迁移账号连上测试库，执行 Fun 后关闭连接。
%% @end
with_database(Test) ->
    Socket = os:getenv("GW_TEST_PG_SOCKET"),
    Address = {local, filename:join(Socket, ".s.PGSQL." ++ os:getenv("PGPORT"))},
    {ok, Admin} = epgsql:connect(Address, "gatewong_migration", "", [
        {port, 0}, {database, "gatewong_test"}
    ]),
    try
        Test(Admin)
    after
        epgsql:close(Admin)
    end.

%% @doc
%% 角色与用户状态变更用例：角色停用降级为只读、角色解绑后拒绝、用户停用与删除后会话与登录都失效。
%% @end
verify_role_changes(Admin, Session, Config) ->
    {ok, 1} = epgsql:squery(
        Admin, "UPDATE eadm_fixture.eadm_role SET rolestatus = 1 WHERE id = 'er0000000001'"
    ),
    {200, _, #{<<"role">> := <<"readonly">>}} = request(get, "session", Session, <<>>, Config),
    {ok, 1} = epgsql:squery(
        Admin,
        "UPDATE eadm_fixture.eadm_userrole SET deleted = true WHERE userid = 'eu0000000001' AND roleid = 'er0000000002'"
    ),
    {403, _, _} = request(get, "session", Session, <<>>, Config),
    {ok, 1} = epgsql:squery(
        Admin, "UPDATE eadm_fixture.eadm_role SET rolestatus = 0 WHERE id = 'er0000000001'"
    ),
    {ok, 1} = epgsql:squery(
        Admin, "UPDATE eadm_fixture.eadm_user SET userstatus = 1 WHERE id = 'eu0000000001'"
    ),
    {401, _, _} = request(get, "session", Session, <<>>, Config),
    {401, _, _} = login(<<"alice">>, <<"test-password">>, Config),
    {ok, 1} = epgsql:squery(
        Admin,
        "UPDATE eadm_fixture.eadm_user SET userstatus = 0, deleted = true WHERE id = 'eu0000000001'"
    ),
    {401, _, _} = request(get, "session", Session, <<>>, Config),
    {401, _, _} = login(<<"alice">>, <<"test-password">>, Config).

%% @doc
%% 以登录名与密码调用登录端点，返回 {状态码, 响应头, 响应体}。
%% @end
login(Login, Password, Config) ->
    request(post, "login", [], json:encode(#{loginname => Login, password => Password}), Config).

%% @doc
%% 用 httpc 向管理台发一次请求并解码 JSON 响应体。
%% @end
request(Method, Path, Headers, Body, Config) ->
    URL = proplists:get_value(url, Config) ++ Path,
    Request =
        case Method of
            get -> {URL, Headers};
            delete -> {URL, Headers};
            _ -> {URL, Headers, "application/json", Body}
        end,
    Profile = proplists:get_value(client_profile, Config, default),
    {ok, {{_, Status, _}, ResponseHeaders, ResponseBody}} =
        httpc:request(Method, Request, [{timeout, 6000}], [{body_format, binary}], Profile),
    {Status, ResponseHeaders, json:decode(ResponseBody)}.

%%====================================================================
%% 测试用例

%%====================================================================

%% @doc
%% 目录生命周期主用例：起一个模拟上游，依次验证渠道、别名、密钥、费率、限流、修复与多协议转发。
%% @end
catalog_lifecycle(Config) ->
    with_upstream(fun(Origin) ->
        verify_migrated_channel(list_to_binary(Origin)),
        verify_catalog(Config, list_to_binary(Origin))
    end).

%% 独立空库运行，真实浏览器经管理接口创建所有业务数据。
browser_lifecycle(Config) ->
    with_upstream(fun(Origin) ->
        Script = os:getenv("GW_BROWSER_SCRIPT"),
        Port = open_port({spawn_executable, os:find_executable("node")}, [
            binary,
            {line, 2048},
            exit_status,
            stderr_to_stdout,
            {args, [Script, proplists:get_value(url, Config), Origin]}
        ]),
        browser_result(Port),
        receive
            {hit, <<"mock-1">>, <<"plain">>} -> ok
        after 1000 -> ct:fail(missing_upstream_request)
        end,
        receive
            {hit, <<"mock-1">>, <<"race">>} -> ok
        after 1000 -> ct:fail(missing_priced_request)
        end,
        receive
            {hit, <<"mock-1">>, <<"plain">>} -> ok
        after 1000 -> ct:fail(missing_soft_budget_request)
        end,
        expect_hit(<<"mock-1">>, <<"partial">>),
        expect_hit(<<"mock-1">>, <<"switch-stream">>),
        expect_hit(<<"mock-2">>, <<"switch-stream">>),
        receive
            {hit, _, _} -> ct:fail(rejected_request_reached_upstream)
        after 0 -> ok
        end,
        with_database(fun(Db) ->
            verify_browser_billing(Db),
            {ok, _, [{<<"0">>, <<"1">>, <<"1">>}]} = epgsql:squery(
                Db,
                "SELECT (SELECT count(*) FROM gatewong.admin_sessions),"
                " (SELECT count(*) FROM gatewong.api_keys WHERE revoked_at IS NOT NULL),"
                " (SELECT count(*) FROM gatewong.reviewed_costs WHERE kind='purchase'"
                " AND confirmed_amount='0.12345678' AND confirmed_currency='CNY')"
            )
        end)
    end).

%% 使用浏览器发布的同一策略验证上海时间的时段边界，不依赖测试运行时钟。
verify_browser_billing(Db) ->
    {ok, _, RateRows} = epgsql:squery(
        Db,
        "SELECT (gatewong.price_at(p.id,t)->'rates')::text"
        " FROM gatewong.price_policies p CROSS JOIN (VALUES"
        " ('2100-01-01 11:59:59+08'::timestamptz),('2100-01-01 12:00+08'),"
        " ('2100-01-02 00:00+08')) x(t) WHERE p.name='Live rates' ORDER BY t"
    ),
    Usage = #{
        <<"prompt_tokens">> => 1200, <<"completion_tokens">> => 300, <<"cache_read_tokens">> => 200
    },
    [<<"0.01940001">>, <<"0.01980001">>, <<"0.01940001">>] = [
        element(1, gw_price:calculate(Usage, json:decode(Rates)))
     || {Rates} <- RateRows
    ],
    {ok, _, [{<<"t">>, <<"t">>, <<"t">>}]} = epgsql:squery(
        Db,
        "SELECT count(*)=5 AND b.spent=sum(coalesce(x.amount,p.amount)) AND b.reserved=0,"
        " bool_and(r.amount=0.021 AND r.state='settled'),"
        " count(f.id)=4 AND bool_and(f.amount=p.amount AND f.version_id=p.version_id)"
        " FROM gatewong.reservations r JOIN gatewong.budget_buckets b USING(key_id,currency,period)"
        " JOIN gatewong.cost_entries p ON (p.request_id,p.seq)=(r.request_id,r.seq) AND p.kind='purchase'"
        " LEFT JOIN gatewong.cost_entries f ON (f.request_id,f.seq)=(r.request_id,r.seq) AND f.kind='reference'"
        " LEFT JOIN gatewong.corrections x ON (x.request_id,x.seq)=(r.request_id,r.seq)"
        " GROUP BY b.key_id,b.currency,b.period,b.spent,b.reserved"
    ).

%% 浏览器验证在途余额及并发拒绝之后才允许模拟上游返回。
browser_result(Port) ->
    receive
        {Port, {data, {eol, <<"release-upstream">>}}} ->
            receive
                {holding, Handler} ->
                    with_database(fun(Db) ->
                        {ok, _, [{<<"t">>}]} = epgsql:squery(
                            Db,
                            "SELECT b.spent=0 AND b.reserved=0.021 AND r.amount=b.reserved AND r.state='held'"
                            " FROM gatewong.reservations r JOIN gatewong.budget_buckets b USING(key_id,currency,period)"
                        )
                    end),
                    Handler ! complete
            after 1000 -> ct:fail(upstream_not_held)
            end,
            browser_result(Port);
        {Port, {data, {eol, <<"browser-jobs:", Step/binary>>}}} ->
            with_database(fun(Db) -> gw_browser_jobs:step(Step, Db) end),
            browser_result(Port);
        {Port, {data, {_, Data}}} ->
            ct:pal("~ts", [Data]),
            browser_result(Port);
        {Port, {exit_status, 0}} ->
            ok;
        {Port, {exit_status, Code}} ->
            ct:fail({browser_failed, Code})
    after 90000 ->
        port_close(Port),
        ct:fail(browser_timeout)
    end.

with_upstream(Test) ->
    Dispatch = cowboy_router:compile([
        {'_', [
            {"/v1/models", ?MODULE, models},
            {"/v1/chat/completions", ?MODULE, {chat, self()}},
            {"/v1/messages", ?MODULE, {anthropic, self()}},
            {"/v1/responses", ?MODULE, {responses, self()}},
            {"/v1beta/[...]", ?MODULE, {gemini, self()}},
            {"/redirect/v1/models", ?MODULE, redirect},
            {"/slow/v1/models", ?MODULE, {slow, self()}}
        ]}
    ]),
    {ok, _} = cowboy:start_clear(
        gw_test_upstream,
        [{ip, {127, 0, 0, 1}}, {port, 0}],
        #{env => #{dispatch => Dispatch}}
    ),
    Origin = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(gw_test_upstream)),
    Keys = [
        "GW_PRIVATE_UPSTREAM_ORIGINS",
        "GW_CHANNEL_KEYS",
        "GW_CHANNEL_KEY_VERSION",
        "GW_EADM_SECRET_KEY"
    ],
    Saved = [{Key, os:getenv(Key)} || Key <- Keys],
    os:putenv("GW_PRIVATE_UPSTREAM_ORIGINS", Origin),
    os:putenv("GW_CHANNEL_KEY_VERSION", "1"),
    os:putenv(
        "GW_CHANNEL_KEYS",
        binary_to_list(
            iolist_to_binary(
                json:encode(#{
                    <<"1">> => base64:encode(<<0:256>>),
                    <<"2">> => base64:encode(binary:copy(<<1>>, 32))
                })
            )
        )
    ),
    os:putenv("GW_EADM_SECRET_KEY", "fixture-secret"),
    try
        Test(Origin)
    after
        cowboy:stop_listener(gw_test_upstream),
        lists:foreach(
            fun
                ({Key, false}) -> os:unsetenv(Key);
                ({Key, Value}) -> os:putenv(Key, Value)
            end,
            Saved
        ),
        with_database(fun(Admin) ->
            {ok, 1} = epgsql:squery(
                Admin, "UPDATE gatewong.snapshot SET version = 0, config = '{}' WHERE singleton"
            )
        end)
    end.

%%====================================================================
%% 内部函数

%%====================================================================

%% 用迁移后实际落库的密文探测模拟上游，并确认旧 ID 已无法通过认证。
verify_migrated_channel(Origin) ->
    Path = filename:join(os:getenv("GW_TEST_PG_SOCKET"), "rekeyed"),
    {ok, Data} = file:read_file(Path),
    [Id, C, N] = binary:split(string:trim(Data), <<"|">>, [global]),
    Cipher = binary:decode_hex(C),
    Nonce = binary:decode_hex(N),
    {error, encryption_unavailable} = gw_upstream:decrypt(
        <<"0123456789abcdef0123456789abcdef">>, Cipher, Nonce, 2
    ),
    {ok, Secret} = gw_upstream:decrypt(Id, Cipher, Nonce, 2),
    ok = gw_upstream:probe(Origin, Secret, <<"openai_compatible">>).

%% @doc
%% 目录用例主体：鉴权、供应商与渠道创建、探测与激活、别名发布、密钥与费率、故障转移与任务调度。
%% @end
verify_catalog(Config, Origin) ->
    {200, LoginHeaders, #{<<"csrf_token">> := CSRF}} = login(
        <<"alice">>, <<"test-password">>, Config
    ),
    Session = session_headers(proplists:get_value("set-cookie", LoginHeaders)),
    Auth = [{"x-csrf-token", binary_to_list(CSRF)} | Session],
    {401, _, _} = call(get, "channels", [], #{}, Config),
    {401, _, _} = call(get, "overview", [], #{}, Config),
    verify_job_claim(Config, Auth),
    ProviderData = #{name => <<"Mock provider">>},
    {403, _, #{<<"error">> := <<"csrf">>}} = call(post, "providers", Session, ProviderData, Config),
    with_database(fun(Admin) ->
        {ok, 1} = epgsql:squery(
            Admin, "UPDATE eadm_fixture.eadm_role SET rolestatus = 1 WHERE id = 'er0000000001'"
        ),
        try
            {200, _, []} = call(get, "channels", Auth, #{}, Config),
            {200, _, #{
                <<"request_count">> := 0,
                <<"first_content_p95_ms">> := null,
                <<"costs">> := []
            }} = call(get, "overview", Auth, #{}, Config),
            {400, _, _} = call(get, "requests?page_size=201", Auth, #{}, Config),
            {400, _, _} = call(get, "costs?group_by=bad", Auth, #{}, Config),
            {403, _, #{<<"error">> := <<"forbidden">>}} = call(
                post, "providers", Auth, ProviderData, Config
            )
        after
            {ok, 1} = epgsql:squery(
                Admin, "UPDATE eadm_fixture.eadm_role SET rolestatus = 0 WHERE id = 'er0000000001'"
            )
        end
    end),
    {201, _, #{<<"id">> := Provider}} = call(post, "providers", Auth, ProviderData, Config),
    ChannelData = #{
        provider_id => Provider,
        name => <<"Mock channel">>,
        base_url => Origin,
        secret => <<"test-channel-key">>
    },
    {400, _, #{<<"error">> := <<"untrusted_upstream">>}} =
        call(
            post, "channels", Auth, ChannelData#{base_url => <<"http://127.0.0.1:12345">>}, Config
        ),
    {201, _, #{<<"id">> := Channel, <<"status">> := <<"pending">>} = Created} =
        call(post, "channels", Auth, ChannelData, Config),
    ?assertEqual(
        nomatch, binary:match(iolist_to_binary(json:encode(Created)), <<"test-channel-key">>)
    ),
    Path = "channels/" ++ binary_to_list(Channel),
    {409, _, _} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {200, _, #{<<"ok">> := true}} = call(post, Path ++ "/test", Auth, #{}, Config),
    {200, _, #{<<"status">> := <<"active">>}} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {201, _, #{<<"id">> := Model}} = call(
        post, Path ++ "/models", Auth, #{upstream_model => <<"mock-1">>}, Config
    ),
    {200, _, _} = call(
        put,
        "channel-models/" ++ binary_to_list(Model) ++ "/token-bounds",
        Auth,
        #{input_token_bound => 1200, output_token_bound => 300},
        Config
    ),
    {201, _, #{<<"id">> := Alias}} = call(
        post, "aliases", Auth, #{name => <<"code-fast">>}, Config
    ),
    AliasPath = "aliases/" ++ binary_to_list(Alias),
    {409, _, _} = call(post, AliasPath ++ "/publish", Auth, #{}, Config),
    Draft = #{routes => [#{channel_model_id => Model, priority => 0, weight => 7}]},
    {200, _, _} = call(put, AliasPath ++ "/routes", Auth, Draft, Config),
    {200, _, [#{<<"eligible">> := true}]} = call(get, AliasPath ++ "/simulate", Auth, #{}, Config),
    {200, _, #{<<"revision">> := 1}} = call(post, AliasPath ++ "/publish", Auth, #{}, Config),
    wait_catalog(
        fun
            (#{<<"code-fast">> := #{<<"revision">> := 1}}) -> true;
            (_) -> false
        end,
        40
    ),
    verify_probe_job(Config, Auth, AliasPath),
    {200, _, _} = call(put, AliasPath ++ "/routes", Auth, #{routes => []}, Config),
    {200, _, [#{<<"revision">> := 1, <<"candidates">> := [#{<<"weight">> := 7}]}]} =
        call(get, AliasPath ++ "/revisions", Auth, #{}, Config),
    {200, _, [#{<<"name">> := <<"code-fast">>}]} = call(
        get, Path ++ "/references", Auth, #{}, Config
    ),
    {409, _, #{<<"error">> := <<"channel_in_use">>}} = call(
        post, Path ++ "/disable", Auth, #{}, Config
    ),
    {409, _, _} = call(delete, Path, Auth, #{}, Config),
    LiveToken = verify_keys(Config, Auth, Alias),
    verify_prices(Config, Auth, Model, Alias),
    verify_limits(Config, Auth, Alias),
    verify_pool_pressure(Config, Auth, Alias),
    verify_recovery(Config, Auth, Alias, Channel),
    verify_chat(Config, LiveToken, Auth),
    verify_native(Config, Origin, Auth),
    % 用新的凭证世代开始多渠道路径。
    {200, _, _} = call(patch, Path, Auth, #{secret => <<"test-channel-key">>}, Config),
    {200, _, #{<<"ok">> := true}} = call(post, Path ++ "/test", Auth, #{}, Config),
    {200, _, _} = call(post, Path ++ "/activate", Auth, #{}, Config),
    verify_failover(Config, LiveToken, Auth, ChannelData, AliasPath, Draft),
    verify_batch_models(Config, Auth),
    verify_daily_job(Config, Auth),
    verify_schedulers(Config, Auth, AliasPath),
    verify_channel_update(Config, Origin, Auth, Path, AliasPath, Draft),
    {200, _, #{<<"data">> := []}} = models(Config, LiveToken),
    with_database(fun(Admin) ->
        {ok, _, [{<<"t">>, <<"t">>}]} = epgsql:squery(
            Admin,
            "SELECT\n"
            "            (SELECT count(*) > 0 FROM gatewong.admin_audit WHERE actor_id = 'eu0000000001'),\n"
            "            NOT EXISTS (SELECT 1 FROM gatewong.admin_audit WHERE details::text LIKE '%test-channel-key%')"
        )
    end).

%% @doc
%% 渠道更新用例：探测过期、回滚不存在的修订、换 base_url 与密钥后重新探测并激活。
%% @end
verify_channel_update(Config, Origin, Auth, Path, AliasPath, Draft) ->
    verify_stale_probe(Config, Origin, Auth, Path),
    {409, _, _} = call(post, AliasPath ++ "/rollback", Auth, #{revision => 2}, Config),
    wait_catalog(fun(Aliases) -> Aliases =:= #{} end, 40),
    {200, _, #{<<"ok">> := false, <<"error">> := <<"http_302">>}} =
        call(post, Path ++ "/test", Auth, #{}, Config),
    {409, _, _} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {200, _, _} = call(
        patch, Path, Auth, #{base_url => Origin, secret => <<"test-channel-key-rotated">>}, Config
    ),
    {200, _, #{<<"ok">> := true}} = call(post, Path ++ "/test", Auth, #{}, Config),
    {200, _, _} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {200, _, _} = call(put, AliasPath ++ "/routes", Auth, Draft, Config),
    {200, _, #{<<"revision">> := 5}} = call(post, AliasPath ++ "/publish", Auth, #{}, Config),
    {200, _, _} = call(post, AliasPath ++ "/disable", Auth, #{}, Config),
    {200, _, #{<<"status">> := <<"disabled">>}} = call(post, Path ++ "/disable", Auth, #{}, Config).

%% @doc
%% 验证探测期间配置被改动时返回 stale_probe。
%% @end
verify_stale_probe(Config, Origin, Auth, Path) ->
    {200, _, #{<<"status">> := <<"pending">>, <<"verified_version">> := null}} =
        call(patch, Path, Auth, #{base_url => <<Origin/binary, "/slow">>}, Config),
    Parent = self(),
    ProbeConfig = [{client_profile, gw_catalog_probe} | Config],
    spawn_link(fun() ->
        Parent ! {probe_reply, call(post, Path ++ "/test", Auth, #{}, ProbeConfig)}
    end),
    receive
        {probe_started, Handler} ->
            {200, _, _} = call(
                patch, Path, Auth, #{base_url => <<Origin/binary, "/redirect">>}, Config
            ),
            Handler ! reply_now
    after 3000 -> ct:fail(probe_not_started)
    end,
    receive
        {probe_reply, {409, _, #{<<"error">> := <<"stale_probe">>}}} -> ok;
        {probe_reply, Other} -> ct:fail({unexpected_probe_reply, Other})
    after 5000 -> ct:fail(probe_not_finished)
    end.

%% @doc
%% 轮询等待配置快照满足给定条件，重试耗尽则失败。
%% @end
wait_catalog(_, 0) ->
    ct:fail(snapshot_not_updated);
wait_catalog(Check, Attempts) ->
    case gw_snapshot:current() of
        {ok, _, #{<<"aliases">> := Aliases}} ->
            case Check(Aliases) of
                true ->
                    ok;
                false ->
                    timer:sleep(100),
                    wait_catalog(Check, Attempts - 1)
            end;
        _ ->
            timer:sleep(100),
            wait_catalog(Check, Attempts - 1)
    end.

%% @doc
%% 把数据编码成 JSON 后调用管理台接口。
%% @end
call(Method, Path, Auth, Data, Config) ->
    request(Method, Path, Auth, json:encode(Data), Config).

%%====================================================================
%% 模拟上游端点

%%====================================================================

%% @doc
%% 模拟上游的 Cowboy 回调，按 State 区分七个端点：慢响应、Chat Completions、重定向、模型列表、Anthropic、Responses、Gemini。
%% @end
init(Req, {slow, Parent} = State) ->
    Parent ! {probe_started, self()},
    receive
        reply_now -> {ok, cowboy_req:reply(200, Req), State}
    after 4000 ->
        {ok, cowboy_req:reply(504, Req), State}
    end;
init(Req, {chat, Parent}) ->
    <<"Bearer test-channel-key">> = cowboy_req:header(<<"authorization">>, Req),
    {ok, Body, Req1} = cowboy_req:read_body(Req),
    #{<<"model">> := Model, <<"messages">> := [#{<<"content">> := Text}]} = json:decode(Body),
    Parent ! {hit, Model, Text},
    Reply =
        case {Model, Text} of
            {_, <<"pg-outage">>} ->
                Parent ! {outage_ready, self()},
                receive
                    resume -> mock_chat(<<"plain">>, Req1)
                after 5000 -> cowboy_req:reply(504, Req1)
                end;
            {<<"mock-1">>, <<"race">>} ->
                Parent ! {holding, self()},
                receive
                    complete -> mock_chat(<<"plain">>, Req1)
                after 6000 -> cowboy_req:reply(504, Req1)
                end;
            {<<"mock-1">>, <<"bad-input">>} ->
                cowboy_req:reply(400, Req1);
            {<<"mock-1">>, <<"unknown-result">>} ->
                cowboy_req:reply(500, Req1);
            {<<"mock-1">>, <<"switch", _/binary>>} ->
                H =
                    case Text of
                        <<"switch-cool">> -> #{<<"retry-after">> => <<"30">>};
                        _ -> #{}
                    end,
                cowboy_req:reply(
                    429,
                    H,
                    json:encode(#{usage => #{prompt_tokens => 2, completion_tokens => 1}}),
                    Req1
                );
            {<<"mock-2">>, <<"switch-stream">>} ->
                %% 让换线后的首字延迟与首条线路有可测量的差异。
                timer:sleep(80),
                mock_chat(Text, Req1);
            {<<"mock-2">>, <<"switch-plain">>} ->
                mock_chat(<<"plain">>, Req1);
            {<<"mock-1">>, <<"cut">>} ->
                mock_chat(<<"broken">>, Req1);
            {_, <<"cancel">>} ->
                R = cowboy_req:stream_reply(
                    200, #{<<"content-type">> => <<"text/event-stream">>}, Req1
                ),
                cowboy_req:stream_body(<<"data: {\"choices\":[]}\n\n">>, nofin, R),
                Parent ! {streaming, self()},
                receive
                    stop -> R
                after 8000 -> R
                end;
            _ ->
                mock_chat(Text, Req1)
        end,
    {ok, Reply, chat};
init(Req, redirect) ->
    Reply = cowboy_req:reply(302, #{<<"location">> => <<"/v1/models">>}, Req),
    {ok, Reply, redirect};
init(Req, models) ->
    Status =
        case
            {cowboy_req:header(<<"authorization">>, Req), cowboy_req:header(<<"x-api-key">>, Req)}
        of
            {<<"Bearer test-channel-key">>, _} ->
                application:get_env(gatewong, mock_probe_code, 200);
            {_, <<"test-channel-key">>} ->
                200;
            {<<"Bearer test-channel-key-rotated">>, _} ->
                200;
            _ ->
                401
        end,
    Reply = cowboy_req:reply(
        Status, #{<<"content-type">> => <<"application/json">>}, <<"{\"data\":[]}">>, Req
    ),
    {ok, Reply, models};
%% Anthropic Messages：凭证放在 x-api-key 里，流式响应使用 event/data 帧，
%% 依次是 message_start、content_block_delta 与 message_stop。
init(Req, {anthropic, Parent}) ->
    <<"test-channel-key">> = cowboy_req:header(<<"x-api-key">>, Req),
    {ok, Body, Req1} = cowboy_req:read_body(Req),
    #{<<"model">> := Model, <<"messages">> := [#{<<"content">> := Text}], <<"stream">> := Stream} =
        json:decode(Body),
    Parent ! {native_bound, maps:get(<<"max_tokens">>, json:decode(Body))},
    Parent ! {anthropic_hit, Model, Text},
    Reply =
        case Stream of
            true ->
                R = cowboy_req:stream_reply(
                    200, #{<<"content-type">> => <<"text/event-stream">>}, Req1
                ),
                cowboy_req:stream_body(
                    <<
                        "event: message_start\ndata: {\"type\":\"message_start\","
                        "\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n"
                    >>,
                    nofin,
                    R
                ),
                cowboy_req:stream_body(
                    [
                        <<
                            "data: {\"type\":\"content_block_delta\",\"delta\":"
                            "{\"type\":\"text_delta\",\"text\":\""
                        >>,
                        <<"你好"/utf8>>,
                        <<"\"}}\n\n">>
                    ],
                    nofin,
                    R
                ),
                cowboy_req:stream_body(
                    <<
                        "data: {\"type\":\"message_delta\",\"usage\":"
                        "{\"output_tokens\":2}}\n\n"
                    >>,
                    nofin,
                    R
                ),
                cowboy_req:stream_body(<<"data: {\"type\":\"message_stop\"}\n\n">>, fin, R);
            false when Text =:= <<"missing">> ->
                cowboy_req:reply(
                    200,
                    #{<<"content-type">> => <<"application/json">>},
                    json:encode(#{
                        <<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => <<"ok">>}]
                    }),
                    Req1
                );
            false ->
                cowboy_req:reply(
                    200,
                    #{<<"content-type">> => <<"application/json">>},
                    json:encode(#{
                        <<"id">> => <<"msg_1">>,
                        <<"stop_reason">> => <<"end_turn">>,
                        <<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => <<"你好"/utf8>>}],
                        <<"usage">> => #{<<"input_tokens">> => 3, <<"output_tokens">> => 2}
                    }),
                    Req1
                )
        end,
    {ok, Reply, anthropic};
%% OpenAI Responses：输入是 input 项，助手文本从 output 消息的部分里读回，
%% 流以 response.completed 结束。
init(Req, {responses, Parent}) ->
    <<"Bearer test-channel-key">> = cowboy_req:header(<<"authorization">>, Req),
    {ok, Body, Req1} = cowboy_req:read_body(Req),
    #{<<"input">> := Input, <<"stream">> := Stream} = json:decode(Body),
    Parent ! {native_bound, maps:get(<<"max_output_tokens">>, json:decode(Body))},
    Parent ! {responses_hit, Input},
    Reply =
        case Stream of
            true ->
                R = cowboy_req:stream_reply(
                    200, #{<<"content-type">> => <<"text/event-stream">>}, Req1
                ),
                cowboy_req:stream_body(
                    <<
                        "data: {\"type\":\"response.output_text.delta\","
                        "\"delta\":\"\xE4\xBD\xA0\xE5\xA5\xBD\"}\n\n"
                    >>,
                    nofin,
                    R
                ),
                cowboy_req:stream_body(
                    <<
                        "data: {\"type\":\"response.completed\",\"response\":{\"usage\":"
                        "{\"input_tokens\":3,\"output_tokens\":2,\"total_tokens\":5}}}\n\n"
                    >>,
                    fin,
                    R
                );
            false ->
                Part = #{<<"type">> => <<"output_text">>, <<"text">> => ?NATIVE_TEXT},
                Message = #{<<"type">> => <<"message">>, <<"content">> => [Part]},
                cowboy_req:reply(
                    200,
                    #{<<"content-type">> => <<"application/json">>},
                    json:encode(#{
                        <<"id">> => <<"resp_1">>,
                        <<"status">> => <<"completed">>,
                        <<"output">> => [Message],
                        <<"usage">> => #{
                            <<"input_tokens">> => 3,
                            <<"output_tokens">> => 2,
                            <<"total_tokens">> => 5
                        }
                    }),
                    Req1
                )
        end,
    {ok, Reply, responses};
%% Gemini generateContent。模型名在路径里，因此路由用通配符；
%% 带 finishReason 的分片结束流。
init(Req, {gemini, Parent}) ->
    case {cowboy_req:method(Req), cowboy_req:header(<<"x-goog-api-key">>, Req)} of
        {<<"GET">>, <<"test-channel-key">>} ->
            Reply = cowboy_req:reply(
                200,
                #{<<"content-type">> => <<"application/json">>},
                <<"{\"models\":[]}">>,
                Req
            ),
            {ok, Reply, gemini};
        {<<"POST">>, <<"test-channel-key">>} ->
            {ok, Body, Req1} = cowboy_req:read_body(Req),
            #{<<"contents">> := Contents} = json:decode(Body),
            Parent !
                {native_bound,
                    maps:get(
                        <<"maxOutputTokens">>, maps:get(<<"generationConfig">>, json:decode(Body))
                    )},
            Parent ! {gemini_hit, Contents},
            Part = #{<<"text">> => ?NATIVE_TEXT},
            Candidate = #{
                <<"finishReason">> => <<"STOP">>,
                <<"content">> => #{<<"parts">> => [Part]}
            },
            Usage = #{
                <<"promptTokenCount">> => 3,
                <<"candidatesTokenCount">> => 2,
                <<"totalTokenCount">> => 5
            },
            Payload = #{<<"candidates">> => [Candidate], <<"usageMetadata">> => Usage},
            Reply =
                case binary:match(cowboy_req:path(Req1), <<"streamGenerateContent">>) of
                    nomatch ->
                        cowboy_req:reply(
                            200,
                            #{<<"content-type">> => <<"application/json">>},
                            json:encode(Payload#{<<"responseId">> => <<"r1">>}),
                            Req1
                        );
                    _ ->
                        R = cowboy_req:stream_reply(
                            200, #{<<"content-type">> => <<"text/event-stream">>}, Req1
                        ),
                        cowboy_req:stream_body(
                            iolist_to_binary([<<"data: ">>, json:encode(Payload), <<"\n\n">>]),
                            fin,
                            R
                        )
                end,
            {ok, Reply, gemini};
        _ ->
            {ok, cowboy_req:reply(401, Req), gemini}
    end.

%%====================================================================
%% 内部函数

%%====================================================================

%% @doc
%% 密钥用例：创建、授权别名、轮换、吊销、过期，并确认审计不泄露明文。
%% @end
verify_keys(Config, Auth, Alias) ->
    {200, _, [#{<<"id">> := Owner}]} = call(get, "users?q=alice", Auth, #{}, Config),
    Data = #{owner_id => Owner, project => <<"tests">>, alias_ids => [Alias]},
    {403, _, _} = call(post, "keys", tl(Auth), Data, Config),
    {400, _, _} = call(post, "keys", Auth, Data#{owner_id => <<"eu0000000002">>}, Config),
    {400, _, _} = call(post, "keys", Auth, Data#{expires_at => <<"2020-01-01T00:00:00Z">>}, Config),
    {201, _, #{<<"id">> := Draft}} = call(
        post, "aliases", Auth, #{name => <<"draft-only">>}, Config
    ),
    {400, _, #{<<"error">> := <<"invalid_alias">>}} =
        call(post, "keys", Auth, Data#{alias_ids => [Draft]}, Config),
    {201, _, #{<<"key">> := Token, <<"id">> := Id}} = call(post, "keys", Auth, Data, Config),
    Path = "keys/" ++ binary_to_list(Id),
    {200, _, [Info]} = call(get, "keys", Auth, #{}, Config),
    ?assertNot(maps:is_key(<<"key">>, Info)),
    ?assertNot(maps:is_key(<<"digest">>, Info)),
    {200, _, #{<<"data">> := [#{<<"id">> := <<"code-fast">>}]}} = models(Config, Token),
    {400, _, _} = call(put, Path ++ "/aliases", Auth, #{alias_ids => [<<"unknown">>]}, Config),
    {200, _, #{<<"data">> := [_]}} = models(Config, Token),
    {200, _, _} = call(put, Path ++ "/aliases", Auth, #{alias_ids => []}, Config),
    {200, _, #{<<"data">> := []}} = models(Config, Token),
    {200, _, _} = call(put, Path ++ "/aliases", Auth, Data, Config),
    {200, _, #{<<"key">> := New}} = call(post, Path ++ "/rotate", Auth, #{}, Config),
    {401, _, _} = models(Config, Token),
    {200, _, #{<<"data">> := [_]}} = models(Config, New),
    with_database(fun(Admin) ->
        {ok, 1} = epgsql:equery(
            Admin, "UPDATE eadm_fixture.eadm_user SET userstatus=1 WHERE id=$1", [Owner]
        ),
        try
            {401, _, _} = models(Config, New)
        after
            epgsql:equery(Admin, "UPDATE eadm_fixture.eadm_user SET userstatus=0 WHERE id=$1", [
                Owner
            ])
        end
    end),
    {200, _, _} = call(post, Path ++ "/revoke", Auth, #{}, Config),
    {401, _, _} = models(Config, New),
    {409, _, _} = call(post, Path ++ "/rotate", Auth, #{}, Config),
    {201, _, #{<<"key">> := Expired, <<"id">> := ExpiredId}} = call(
        post, "keys", Auth, Data, Config
    ),
    with_database(fun(Admin) ->
        {ok, 1} = epgsql:equery(
            Admin, "UPDATE gatewong.api_keys SET expires_at=now() WHERE id=$1", [ExpiredId]
        ),
        {ok, _, [{false}]} = epgsql:equery(
            Admin,
            "SELECT EXISTS (\n"
            "            SELECT 1 FROM gatewong.admin_audit WHERE strpos(details::text,$1)>0 OR strpos(details::text,$2)>0)",
            [Token, New]
        )
    end),
    {401, _, _} = models(Config, Expired),
    {201, _, #{<<"key">> := Live}} = call(
        post, "keys", Auth, Data#{expires_at => <<"2099-01-01T00:00:00Z">>}, Config
    ),
    Live.

%% @doc
%% 用给定密钥调用 /v1/models 并返回解码后的响应体。
%% @end
models(Config, Token) ->
    Base = string:split(proplists:get_value(url, Config), "/api/admin/"),
    request(
        get,
        "/v1/models",
        [{"authorization", "Bearer " ++ binary_to_list(Token)}],
        <<>>,
        [{url, hd(Base)}]
    ).

%% @doc
%% 模拟 Chat Completions 上游，按文本返回拒绝、普通响应或流式响应。
%% @end
mock_chat(<<"reject">>, Req) ->
    cowboy_req:reply(429, #{}, <<"private error">>, Req);
mock_chat(<<"plain">>, Req) ->
    cowboy_req:reply(
        200,
        #{<<"content-type">> => <<"application/json">>},
        json:encode(#{
            model => <<"mock-1">>,
            usage => #{
                prompt_tokens => 1200,
                completion_tokens => 300,
                prompt_tokens_details => #{cached_tokens => 200}
            },
            choices => [#{message => #{content => <<"ok">>}}]
        }),
        Req
    );
mock_chat(Text, Req) ->
    R = cowboy_req:stream_reply(
        200, #{<<"content-type">> => <<"text/event-stream; charset=utf-8">>}, Req
    ),
    cowboy_req:stream_body(<<"data: {\"choices\":[{\"delta\":{\"content\":\"", 228>>, nofin, R),
    timer:sleep(20),
    cowboy_req:stream_body(
        <<189, 160, "\"}}]}\r\n\r\ndata: {\"choices\":[],\r\ndata: \"usa">>, nofin, R
    ),
    timer:sleep(20),
    Tail =
        case Text of
            <<"broken">> ->
                <<>>;
            <<"partial">> ->
                <<"ge\":{\"prompt_tokens\":5,\"completion_tokens\":3}}\n\n">>;
            _ ->
                <<"ge\":{\"prompt_tokens\":5,\"completion_tokens\":3,\"total_tokens\":8}}\n\ndata: [DONE]\n\n">>
        end,
    cowboy_req:stream_body(Tail, fin, R),
    R.

%% @doc
%% 对话端点用例：鉴权、模型授权、普通与流式响应、错误体不泄露上游内容、用量记账。
%% @end
verify_chat(Config, Token, Auth) ->
    {401, _, _} = chat(Config, <<"bad">>, <<"plain">>, <<"code-fast">>),
    {403, _, _} = chat(Config, Token, <<"plain">>, <<"mock-1">>),
    {200, PlainHeaders, Body} = chat(Config, Token, <<"plain">>, <<"code-fast">>),
    #{<<"model">> := <<"code-fast">>} = json:decode(Body),
    {429, _, Error} = chat(Config, Token, <<"reject">>, <<"code-fast">>),
    ?assertEqual(nomatch, binary:match(Error, <<"private error">>)),
    {200, Headers, Stream} = chat(Config, Token, <<"stream">>, <<"code-fast">>),
    ?assertNotEqual(nomatch, binary:match(Stream, <<228, 189, 160>>)),
    ?assertNotEqual(nomatch, binary:match(Stream, <<"data: [DONE]">>)),
    ?assertEqual(nomatch, binary:match(Stream, <<"mock-1">>)),
    Id = list_to_integer(proplists:get_value("x-request-id", Headers)),
    with_database(fun(Admin) ->
        {ok, _, [{<<"completed">>, <<"8">>, true}]} = epgsql:equery(
            Admin,
            "SELECT status,usage->>'total_tokens', first_content_ms IS NOT NULL\n"
            "             FROM gatewong.attempts WHERE request_id=$1",
            [Id]
        )
    end),
    check_costs(Config, Auth, PlainHeaders, <<"0.01940000">>),
    check_costs(Config, Auth, Headers, <<"0.00014000">>),
    verify_concurrent_settlement(Id),
    verify_cancel(Token),
    {200, _, Broken} = chat(Config, Token, <<"broken">>, <<"code-fast">>),
    ?assertEqual(nomatch, binary:match(Broken, <<"[DONE]">>)),
    ?assertNotEqual(nomatch, binary:match(Broken, <<"stream_interrupted">>)).

%% 原生协议渠道：网关把 Chat Completions 翻成厂商线格式再翻回来，
%% 因此调用方看到的契约不变。
%% @doc
%% 原生协议用例：依次验证 Anthropic、Responses 与 Gemini 三种适配器。
%% @end
verify_native(Config, Origin, Auth) ->
    verify_protocol(
        Config, Origin, Auth, <<"anthropic_messages">>, <<"claude-sonnet">>, <<"claude-fast">>
    ),
    verify_protocol(Config, Origin, Auth, <<"openai_responses">>, <<"gpt-5">>, <<"resp-fast">>),
    verify_protocol(Config, Origin, Auth, <<"gemini">>, <<"gemini-2.0">>, <<"gemini-fast">>).

%% @doc
%% 为一种原生协议建渠道与别名，验证普通与流式响应的中文内容与结束标记。
%% @end
verify_protocol(Config, Origin, Auth, Protocol, UpstreamModel, AliasName) ->
    {200, _, [#{<<"id">> := Owner}]} = call(get, "users?q=alice", Auth, #{}, Config),
    Name = <<"mock-", Protocol/binary>>,
    {201, _, #{<<"id">> := Provider}} = call(post, "providers", Auth, #{name => Name}, Config),
    ChannelData = #{
        provider_id => Provider,
        name => Name,
        base_url => Origin,
        protocol => Protocol,
        secret => <<"test-channel-key">>
    },
    {201, _, #{<<"id">> := Channel, <<"status">> := <<"pending">>}} =
        call(post, "channels", Auth, ChannelData, Config),
    Path = "channels/" ++ binary_to_list(Channel),
    {200, _, #{<<"ok">> := true}} = call(post, Path ++ "/test", Auth, #{}, Config),
    {200, _, #{<<"status">> := <<"active">>}} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {200, _, #{
        <<"protocol">> := Protocol,
        <<"status">> := <<"active">>,
        <<"config_version">> := 1,
        <<"verified_version">> := 1
    }} = call(patch, Path, Auth, #{name => <<Name/binary, "-edited">>}, Config),
    {201, _, #{<<"id">> := Model}} = call(
        post,
        Path ++ "/models",
        Auth,
        #{upstream_model => UpstreamModel},
        Config
    ),
    MPath = "channel-models/" ++ binary_to_list(Model),
    {200, _, _} = call(
        put,
        MPath ++ "/token-bounds",
        Auth,
        #{input_token_bound => 1200, output_token_bound => 300},
        Config
    ),
    {200, _, Policies} = call(get, "price-policies", Auth, #{}, Config),
    [Price] = [P || #{<<"id">> := P, <<"name">> := <<"primary">>} <- Policies],
    {200, _, _} = call(put, MPath ++ "/price-policy", Auth, #{policy_id => Price}, Config),
    {201, _, #{<<"id">> := Alias}} = call(post, "aliases", Auth, #{name => AliasName}, Config),
    AliasPath = "aliases/" ++ binary_to_list(Alias),
    {200, _, _} = call(
        put,
        AliasPath ++ "/routes",
        Auth,
        #{routes => [#{channel_model_id => Model, priority => 0, weight => 1}]},
        Config
    ),
    {200, _, #{<<"revision">> := 1}} = call(post, AliasPath ++ "/publish", Auth, #{}, Config),
    wait_catalog(fun(A) -> maps:is_key(AliasName, A) end, 40),
    {201, _, #{<<"key">> := Token}} = call(
        post,
        "keys",
        Auth,
        #{owner_id => Owner, project => <<"native">>, alias_ids => [Alias]},
        Config
    ),
    KPath = key_path(Token),
    budget(Config, Auth, KPath, <<"CNY">>, <<"0.02099999">>),
    {429, _, _} = chat(Config, Token, <<"plain">>, AliasName),
    budget(Config, Auth, KPath, <<"CNY">>, <<"1">>),
    {400, _, _} = chat(Config, Token, <<"plain">>, AliasName, #{seed => 1}),
    {200, _, [#{<<"reserved">> := <<"0">>}]} = call(get, KPath ++ "/budgets", Auth, #{}, Config),
    {200, PlainH, Body} = chat(Config, Token, <<"plain">>, AliasName),
    verify_native_cost(PlainH, 300, <<"0.02100000">>, Auth, Config),
    #{<<"model">> := AliasName} = json:decode(Body),
    ?assertNotEqual(nomatch, binary:match(Body, ?NATIVE_TEXT)),
    {200, StreamH, Stream} = chat(Config, Token, <<"stream">>, AliasName, #{
        max_completion_tokens => 100
    }),
    verify_native_cost(StreamH, 100, <<"0.01500000">>, Auth, Config),
    Frames = [
        json:decode(D)
     || <<"data: ", D/binary>> <- binary:split(Stream, <<"\n\n">>, [global]), D =/= <<"[DONE]">>
    ],
    ?assertMatch(
        #{<<"prompt_tokens">> := 3, <<"completion_tokens">> := 2, <<"total_tokens">> := 5},
        lists:last([U || #{<<"usage">> := U} <- Frames])
    ),
    case Protocol of
        <<"anthropic_messages">> ->
            {200, MissingH, _} = chat(Config, Token, <<"missing">>, AliasName, #{max_tokens => 50}),
            receive
                {native_bound, 50} -> ok
            after 1000 -> ct:fail(missing_limit)
            end,
            {200, _, [#{<<"status">> := <<"NO_USAGE">>, <<"amount">> := null}, _]} = costs(
                MissingH, Auth, Config
            ),
            {200, _, [#{<<"reserved">> := <<"0.01350000">>, <<"spent">> := <<"0.00018000">>}]} =
                call(get, KPath ++ "/budgets", Auth, #{}, Config),
            {200, _, #{<<"pending_count">> := 1}} = call(
                get,
                "overview?request_id=" ++ proplists:get_value("x-request-id", MissingH),
                Auth,
                #{},
                Config
            );
        _ ->
            ok
    end,
    ?assertNotEqual(nomatch, binary:match(Stream, ?NATIVE_TEXT)),
    ?assertNotEqual(nomatch, binary:match(Stream, <<"data: [DONE]">>)),
    %% 后续断言要求目录里没有已发布别名、也没有激活渠道，因此定时巡检集合为空。
    {200, _, #{<<"published">> := false}} = call(post, AliasPath ++ "/disable", Auth, #{}, Config),
    wait_catalog(fun(A) -> not maps:is_key(AliasName, A) end, 40),
    {200, _, #{
        <<"protocol">> := <<"openai_compatible">>,
        <<"config_version">> := 2,
        <<"verified_version">> := null,
        <<"status">> := <<"pending">>
    }} =
        call(patch, Path, Auth, #{protocol => <<"openai_compatible">>}, Config),
    {409, _, _} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {200, _, #{<<"status">> := <<"disabled">>}} = call(post, Path ++ "/disable", Auth, #{}, Config).

%% @doc
%% 向 /v1/chat/completions 发一次请求，按文本决定是否流式。
%% @end
chat(Config, Token, Text, Model) ->
    chat(Config, Token, Text, Model, #{}).

verify_native_cost(Headers, Limit, Reserved, Auth, Config) ->
    receive
        {native_bound, N} -> ?assertEqual(Limit, N)
    after 1000 -> ct:fail(no_limit)
    end,
    Id = list_to_integer(proplists:get_value("x-request-id", Headers)),
    {ok, _, [{Reserved, <<"settled">>}]} = gw_db:query(
        "SELECT amount::text,state FROM gatewong.reservations WHERE request_id=$1", [Id]
    ),
    {200, _, [
        #{
            <<"status">> := <<"PRICED">>,
            <<"amount">> := <<"0.00009000">>,
            <<"usage">> := #{
                <<"prompt_tokens">> := 3, <<"completion_tokens">> := 2, <<"total_tokens">> := 5
            }
        },
        _
    ]} =
        costs(Headers, Auth, Config).

chat(Config, Token, Text, Model, Options) ->
    [Root | _] = string:split(proplists:get_value(url, Config), "/api/admin/"),
    Headers = [{"authorization", "Bearer " ++ binary_to_list(Token)}],
    Payload = #{
        model => Model,
        stream =>
            not lists:member(Text, [<<"missing">>, <<"plain">>, <<"switch-plain">>, <<"pg-outage">>]),
        messages => [#{role => <<"user">>, content => Text}]
    },
    Request = {
        Root ++ "/v1/chat/completions",
        Headers,
        "application/json",
        json:encode(maps:merge(Payload, Options))
    },
    {ok, {{_, Status, _}, ResponseHeaders, Body}} =
        httpc:request(post, Request, [{timeout, 6000}], [{body_format, binary}]),
    {Status, ResponseHeaders, Body}.

%% @doc
%% 验证客户端断开连接后上游请求被取消且账本按中断落定。
%% @end
verify_cancel(Token) -> verify_cancel(Token, fun() -> ok end).

verify_cancel(Token, During) ->
    {ok, Conn} = gun:open({127, 0, 0, 1}, ranch:get_port(gw_http_listener), #{retry => 0}),
    {ok, _} = gun:await_up(Conn),
    Headers = [
        {<<"authorization">>, <<"Bearer ", Token/binary>>},
        {<<"content-type">>, <<"application/json">>}
    ],
    Payload = #{
        model => <<"code-fast">>,
        stream => true,
        messages => [#{role => <<"user">>, content => <<"cancel">>}]
    },
    Ref = gun:post(Conn, <<"/v1/chat/completions">>, Headers, json:encode(Payload)),
    {response, nofin, 200, H} = gun:await(Conn, Ref),
    {data, nofin, _} = gun:await(Conn, Ref),
    Id = binary_to_integer(proplists:get_value(<<"x-request-id">>, H)),
    receive
        {streaming, Pid} ->
            During(),
            Monitor = monitor(process, Pid),
            gun:close(Conn),
            receive
                {'DOWN', Monitor, process, Pid, _} -> ok
            after 4000 -> ct:fail(upstream_still_running)
            end
    after 2000 -> ct:fail(no_stream)
    end,
    with_database(fun(Admin) -> wait_interrupted(Admin, Id, 30) end).

%% @doc
%% 轮询等待请求状态变成 interrupted。
%% @end
wait_interrupted(_, _, 0) ->
    ct:fail(call_not_closed);
wait_interrupted(Admin, Id, N) ->
    case epgsql:equery(Admin, "SELECT status FROM gatewong.requests WHERE id=$1", [Id]) of
        {ok, _, [{<<"interrupted">>}]} ->
            ok;
        _ ->
            timer:sleep(50),
            wait_interrupted(Admin, Id, N - 1)
    end.

%% @doc
%% 费率用例：分时段费率发布、重叠校验、按时间取价与策略绑定。
%% @end
verify_prices(Config, Auth, Model, Alias) ->
    {201, _, #{<<"id">> := Id}} = call(
        post, "price-policies", Auth, #{name => <<"primary">>}, Config
    ),
    Path = "price-policies/" ++ binary_to_list(Id) ++ "/versions",
    Base = #{
        day_type => <<"ALL">>,
        start_min => 0,
        end_min => 1440,
        input_price => <<"10">>,
        output_price => <<"30">>,
        cache_read_price => <<"2">>
    },
    Version = #{currency => <<"CNY">>, effective_at => <<"2020-01-01T00:00:00Z">>},
    {400, _, _} = call(post, Path, Auth, Version#{periods => [Base, Base]}, Config),
    Weekend = Base#{day_type => <<"WEEKEND">>},
    Grid = [
        Base,
        Weekend#{end_min => 480, input_price => <<"1">>},
        Weekend#{start_min => 480, input_price => <<"2">>}
    ],
    {201, _, _} = call(post, Path, Auth, Version#{periods => Grid}, Config),
    {201, _, _} = call(
        post,
        Path,
        Auth,
        Version#{periods => [Base], effective_at => <<"2022-01-01T00:00:00Z">>},
        Config
    ),
    {200, _, [_, _]} = call(get, Path, Auth, #{}, Config),
    with_database(fun(Admin) ->
        {ok, _, [{<<"10">>}, {<<"1">>}, {<<"2">>}, {<<"10">>}]} =
            epgsql:equery(
                Admin,
                "SELECT gatewong.price_at($1,t)->'rates'->>'input_price'\n"
                "                FROM (VALUES ('2021-01-01 15:59Z'::timestamptz),('2021-01-01 16:00Z'),\n"
                "                      ('2021-01-02 00:00Z'),('2022-01-02 00:00Z')) x(t) ORDER BY t",
                [Id]
            )
    end),
    {200, _, _} = call(
        put,
        "channel-models/" ++ binary_to_list(Model) ++ "/price-policy",
        Auth,
        #{policy_id => Id},
        Config
    ),
    {200, _, _} = call(
        put,
        "aliases/" ++ binary_to_list(Alias) ++ "/price-policy",
        Auth,
        #{policy_id => Id},
        Config
    ).

%% @doc
%% 并发结算两次后校验采购价与参考价两条成本记录。
%% @end
check_costs(Config, Auth, Headers, Amount) ->
    Id = list_to_integer(proplists:get_value("x-request-id", Headers)),
    Parent = self(),
    [
        spawn_link(fun() ->
            Parent ! {settled, gw_ledger:settle(#{id => Id}, interrupted)}
        end)
     || _ <- [1, 2]
    ],
    [
        receive
            {settled, ok} -> ok
        after 4000 -> ct:fail(settlement_timeout)
        end
     || _ <- [1, 2]
    ],
    {200, _, [
        #{<<"kind">> := <<"purchase">>, <<"amount">> := Amount, <<"status">> := <<"PRICED">>},
        #{<<"kind">> := <<"reference">>, <<"amount">> := Amount}
    ]} =
        call(get, "requests/" ++ integer_to_list(Id) ++ "/costs", Auth, #{}, Config).

%% @doc
%% 验证同一尝试被并发结算时只落一条记录，且无费率时转入待复核。
%% @end
verify_concurrent_settlement(Original) ->
    with_database(fun(Admin) ->
        {ok, 1, _, [{Id}]} = epgsql:equery(
            Admin,
            "INSERT INTO gatewong.requests(key_id,owner_id,alias_id,revision)\n"
            "            SELECT key_id,owner_id,alias_id,revision FROM gatewong.requests WHERE id=$1\n"
            "            RETURNING id",
            [Original]
        ),
        {ok, 1} = epgsql:equery(
            Admin,
            "INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,\n"
            "            config_version,billing_mode,purchase_price,reference_price)\n"
            "            SELECT $1,seq,channel_model_id,config_version,billing_mode,purchase_price,reference_price\n"
            "            FROM gatewong.attempts WHERE request_id=$2",
            [Id, Original]
        ),
        {ok, 1} = epgsql:squery(
            Admin, "UPDATE gatewong.aliases SET price_policy_id=NULL WHERE name='code-fast'"
        ),
        {ok, [], []} = epgsql:squery(Admin, "BEGIN"),
        {ok, _, [_]} = epgsql:equery(
            Admin, "SELECT seq FROM gatewong.attempts WHERE request_id=$1 FOR UPDATE", [Id]
        ),
        Parent = self(),
        Call = #{id => Id, usage => #{<<"prompt_tokens">> => 5, <<"completion_tokens">> => 3}},
        [
            spawn_link(fun() -> Parent ! {race, gw_ledger:settle(Call, interrupted)} end)
         || _ <- [1, 2]
        ],
        timer:sleep(50),
        {ok, [], []} = epgsql:squery(Admin, "COMMIT"),
        [
            receive
                {race, ok} -> ok
            after 4000 -> ct:fail(race_timeout)
            end
         || _ <- [1, 2]
        ],
        {ok, _, [{2, <<"0.00014000">>}]} = epgsql:equery(
            Admin,
            "SELECT count(*),min(amount)::text FROM gatewong.cost_entries\n"
            "             WHERE request_id=$1 AND status='PENDING_REVIEW'",
            [Id]
        )
    end).

%% @doc
%% 故障转移用例：主渠道失败后切换到备用渠道，覆盖预算、熔断与回滚。
%% @end
verify_failover(Config, Token, Auth, ChannelData, AliasPath, #{routes := [Primary]} = Draft) ->
    {201, _, #{<<"id">> := Channel}} = call(
        post, "channels", Auth, ChannelData#{name => <<"backup">>}, Config
    ),
    Path = "channels/" ++ binary_to_list(Channel),
    {200, _, #{<<"ok">> := true}} = call(post, Path ++ "/test", Auth, #{}, Config),
    {200, _, _} = call(post, Path ++ "/activate", Auth, #{}, Config),
    {201, _, #{<<"id">> := Model}} = call(
        post,
        Path ++ "/models",
        Auth,
        #{
            upstream_model => <<"mock-2">>,
            capabilities => #{input_token_bound => 1200, output_token_bound => 300}
        },
        Config
    ),
    {201, _, #{<<"id">> := Policy}} = call(
        post, "price-policies", Auth, #{name => <<"backup">>}, Config
    ),
    Day = #{
        day_type => <<"ALL">>,
        start_min => 0,
        end_min => 1440,
        input_price => <<"20">>,
        output_price => <<"40">>
    },
    {201, _, _} = call(
        post,
        "price-policies/" ++ binary_to_list(Policy) ++ "/versions",
        Auth,
        #{currency => <<"USD">>, periods => [Day]},
        Config
    ),
    Bind = #{policy_id => Policy},
    {200, _, _} = call(
        put, "channel-models/" ++ binary_to_list(Model) ++ "/price-policy", Auth, Bind, Config
    ),
    {200, _, _} = call(put, AliasPath ++ "/price-policy", Auth, Bind, Config),
    Backup = #{channel_model_id => Model, priority => 1, weight => 100},
    {200, _, _} = call(put, AliasPath ++ "/routes", Auth, #{routes => [Primary, Backup]}, Config),
    {200, _, #{<<"revision">> := 2}} = call(post, AliasPath ++ "/publish", Auth, #{}, Config),
    wait_catalog(
        fun
            (#{<<"code-fast">> := #{<<"revision">> := 2}}) -> true;
            (_) -> false
        end,
        40
    ),
    lists:foreach(
        fun({Text, Code}) ->
            {Code, _, _} = chat(Config, Token, Text, <<"code-fast">>),
            expect_hit(<<"mock-1">>, Text),
            receive
                {hit, _, Text} -> ct:fail(unexpected_retry)
            after 30 -> ok
            end
        end,
        [{<<"bad-input">>, 400}, {<<"unknown-result">>, 502}]
    ),
    KeyPath = key_path(Token),
    budget(Config, Auth, KeyPath, <<"CNY">>, <<"1">>),
    budget(Config, Auth, KeyPath, <<"USD">>, <<"0.035">>),
    {429, _, Denied} = chat(Config, Token, <<"switch-denied">>, <<"code-fast">>),
    #{<<"error">> := #{<<"code">> := <<"budget_exhausted">>}} = json:decode(Denied),
    expect_hit(<<"mock-1">>, <<"switch-denied">>),
    receive
        {hit, _, <<"switch-denied">>} -> ct:fail(unfunded_attempt)
    after 30 -> ok
    end,
    budget(Config, Auth, KeyPath, <<"USD">>, <<"1">>),
    check_switch(Config, Token, Auth, <<"switch-plain">>, <<"0.03600000">>),
    check_switch(Config, Token, Auth, <<"switch-stream">>, <<"0.00022000">>),
    {200, _, [
        #{<<"spent">> := <<"0.00015000">>, <<"reserved">> := <<"0.00000000">>},
        #{<<"spent">> := <<"0.03622000">>, <<"reserved">> := <<"0.00000000">>}
    ]} =
        call(get, KeyPath ++ "/budgets", Auth, #{}, Config),
    {200, H, Broken} = chat(Config, Token, <<"cut">>, <<"code-fast">>),
    ?assertNotEqual(nomatch, binary:match(Broken, <<"stream_interrupted">>)),
    expect_hit(<<"mock-1">>, <<"cut">>),
    receive
        {hit, _, <<"cut">>} -> ct:fail(replayed_stream)
    after 50 -> ok
    end,
    {200, _, [#{<<"seq">> := 1}, #{<<"seq">> := 1}]} = costs(H, Auth, Config),
    check_switch(Config, Token, Auth, <<"switch-cool">>, <<"0.00022000">>),
    {200, _, [
        #{<<"channel_model_id">> := Model, <<"eligible">> := true},
        #{<<"excluded_reason">> := <<"circuit_open">>}
    ]} =
        call(get, AliasPath ++ "/simulate", Auth, #{}, Config),
    {200, _, _} = chat(Config, Token, <<"bypass">>, <<"code-fast">>),
    expect_hit(<<"mock-2">>, <<"bypass">>),
    receive
        {hit, _, <<"bypass">>} -> ct:fail(ignored_retry_after)
    after 50 -> ok
    end,
    {200, _, _} = call(put, AliasPath ++ "/routes", Auth, Draft, Config),
    {200, _, #{<<"revision">> := 3}} = call(post, AliasPath ++ "/publish", Auth, #{}, Config),
    {200, _, _} = call(post, Path ++ "/disable", Auth, #{}, Config),
    {200, _, #{
        <<"revision">> := 4,
        <<"source_revision">> := 2,
        <<"candidates">> := [#{<<"upstream_model">> := <<"mock-1">>}]
    }} =
        call(post, AliasPath ++ "/rollback", Auth, #{revision => 2}, Config),
    {200, _, #{<<"status">> := <<"disabled">>}} = call(get, Path, Auth, #{}, Config),
    wait_catalog(
        fun
            (
                #{
                    <<"code-fast">> := #{
                        <<"revision">> := 4,
                        <<"candidates">> := [#{<<"upstream_model">> := <<"mock-1">>}]
                    }
                }
            ) ->
                true;
            (_) ->
                false
        end,
        40
    ).

%% @doc
%% 验证一次切换：两次尝试各自的成本、概览统计与请求明细。
%% @end
check_switch(Config, Token, Auth, Text, Amount) ->
    {200, Headers, Body} = chat(Config, Token, Text, <<"code-fast">>),
    expect_hit(<<"mock-1">>, Text),
    expect_hit(<<"mock-2">>, Text),
    case Text of
        <<"switch-plain">> -> #{<<"model">> := <<"code-fast">>} = json:decode(Body);
        _ -> ?assertNotEqual(nomatch, binary:match(Body, <<"[DONE]">>))
    end,
    Id = list_to_integer(proplists:get_value("x-request-id", Headers)),
    ok = gw_ledger:settle(#{id => Id, seq => 1}, interrupted),
    ok = gw_ledger:settle(#{id => Id, seq => 2}, interrupted),
    {200, _, [
        #{
            <<"seq">> := 1,
            <<"kind">> := <<"purchase">>,
            <<"currency">> := <<"CNY">>,
            <<"failure_reason">> := <<"http_429">>,
            <<"status">> := <<"PENDING_REVIEW">>,
            <<"amount">> := <<"0.00005000">>
        },
        #{
            <<"seq">> := 2,
            <<"kind">> := <<"purchase">>,
            <<"currency">> := <<"USD">>,
            <<"status">> := <<"PRICED">>,
            <<"amount">> := Amount
        },
        #{<<"seq">> := 2, <<"kind">> := <<"reference">>, <<"amount">> := Amount}
    ]} =
        costs(Headers, Auth, Config),
    Query = "?request_id=" ++ integer_to_list(Id),
    Tokens =
        case Text of
            <<"switch-plain">> -> 1503;
            _ -> 11
        end,
    {200, _, #{
        <<"request_count">> := 1,
        <<"attempt_count">> := 2,
        <<"success_count">> := 1,
        <<"total_tokens">> := Tokens,
        <<"costs">> := [
            #{
                <<"currency">> := <<"CNY">>,
                <<"pending_amount">> := <<"0.00005000">>,
                <<"confirmed_amount">> := null
            },
            #{<<"currency">> := <<"USD">>, <<"confirmed_amount">> := Amount}
        ]
    }} =
        call(get, "overview" ++ Query, Auth, #{}, Config),
    {200, _, #{<<"items">> := [#{<<"attempt_count">> := 2, <<"pending_count">> := 1}]}} =
        call(get, "requests" ++ Query, Auth, #{}, Config),
    {200, _,
        #{
            <<"attempts">> := [
                #{<<"failure_reason">> := <<"http_429">>},
                #{<<"confirmed_amount">> := Amount, <<"costs">> := [_, _]}
            ]
        } = Detail} =
        call(get, "requests/" ++ integer_to_list(Id), Auth, #{}, Config),
    ?assertEqual(
        nomatch, binary:match(iolist_to_binary(json:encode(Detail)), <<"test-channel-key">>)
    ),
    {200, _, #{<<"total">> := 2}} = call(
        get, "costs" ++ Query ++ "&group_by=channel", Auth, #{}, Config
    ).

%% @doc
%% 读取某次请求的成本明细。
%% @end
costs(Headers, Auth, Config) ->
    Id = proplists:get_value("x-request-id", Headers),
    call(get, "requests/" ++ Id ++ "/costs", Auth, #{}, Config).

%% @doc
%% 等待模拟上游收到指定模型与文本的请求，超时则失败。
%% @end
expect_hit(Model, Text) ->
    receive
        {hit, Model, Text} -> ok
    after 1000 -> ct:fail({missing_hit, Model, Text})
    end.

%% @doc
%% 按密钥令牌算出它在管理台里的路径。
%% @end
key_path(Token) ->
    {ok, _, [{Key}]} = gw_db:query("SELECT id FROM gatewong.api_keys WHERE digest=$1", [
        crypto:hash(sha256, Token)
    ]),
    "keys/" ++ binary_to_list(Key).

%% @doc
%% 设置密钥的硬预算。
%% @end
budget(Config, Auth, Path, Currency, Ceiling) ->
    Data = #{mode => <<"hard">>, currency => Currency, ceiling => Ceiling},
    {200, _, _} = call(put, Path ++ "/budgets", Auth, Data, Config).

%% @doc
%% 设置密钥的限流参数。
%% @end
limits(Config, Auth, Path, RPM, TPM, Max) ->
    Data = #{rpm => RPM, tpm => TPM, concurrency => Max},
    {200, _, _} = call(put, Path ++ "/limits", Auth, Data, Config).

%% @doc
%% 限流用例：RPM、TPM、并发三项限额与预算预占、软预算超限。
%% @end
verify_limits(Config, Auth, Alias) ->
    Data = #{project => <<"limits">>, owner_id => <<"eu0000000001">>, alias_ids => [Alias]},
    {201, _, #{<<"key">> := Token}} = call(post, "keys", Auth, Data, Config),
    Path = key_path(Token),
    budget(Config, Auth, Path, <<"CNY">>, <<"0.021">>),
    race_budget(Config, Auth, Path, Token),
    limits(Config, Auth, Path, 1, 0, 0),
    assert_limited(Config, Token, <<"rpm">>),
    limits(Config, Auth, Path, 0, 2999, 0),
    assert_limited(Config, Token, <<"tpm">>),
    limits(Config, Auth, Path, 0, 0, 1),
    budget(Config, Auth, Path, <<"CNY">>, <<"1">>),
    verify_cancel(Token, fun() -> assert_limited(Config, Token, <<"concurrency">>) end),
    {200, _, [#{<<"reserved">> := <<"0.02100000">>}]} = call(
        get, Path ++ "/budgets", Auth, #{}, Config
    ),
    {200, _, Broken} = chat(Config, Token, <<"partial">>, <<"code-fast">>),
    ?assertNotEqual(nomatch, binary:match(Broken, <<"stream_interrupted">>)),
    {200, _, [#{<<"spent">> := <<"0.01954000">>, <<"reserved">> := <<"0.02100000">>}]} =
        call(get, Path ++ "/budgets", Auth, #{}, Config),
    {200, _, _} = call(
        put,
        Path ++ "/budgets",
        Auth,
        #{mode => <<"soft">>, currency => <<"CNY">>, ceiling => <<"0.001">>},
        Config
    ),
    {200, _, _} = chat(Config, Token, <<"plain">>, <<"code-fast">>),
    {200, _, [#{<<"spent">> := <<"0.03894000">>, <<"at_limit">> := true}]} =
        call(get, Path ++ "/budgets", Auth, #{}, Config),
    verify_repair(Config, Auth, Path).

%% @doc
%% 修复用例：对账、金额更正、预算重算、报表统计与分页。
%% @end
verify_repair(Config, Auth, Path) ->
    {200, _, Cases} = call(get, "reconciliation", Auth, #{}, Config),
    [Missing] = [C || #{<<"reservation_state">> := <<"review">>} = C <- Cases],
    [Partial] = [C || #{<<"original_status">> := <<"PENDING_REVIEW">>} = C <- Cases],
    #{<<"request_id">> := Id, <<"original_amount">> := null} = Missing,
    #{<<"request_id">> := Other, <<"original_amount">> := <<"0.00014000">>} = Partial,
    verify_bill_pages(Config, Auth, Id),
    "keys/" ++ Key = Path,
    Query = "?key_id=" ++ Key,
    {400, _, _} = call(get, "overview?date=2026-02-30", Auth, #{}, Config),
    {200, _, #{
        <<"request_count">> := 4,
        <<"success_count">> := 2,
        <<"total_tokens">> := 3008,
        <<"pending_count">> := 2,
        <<"costs">> := [
            #{
                <<"unknown_count">> := 1,
                <<"pending_amount">> := <<"0.00014000">>,
                <<"confirmed_amount">> := <<"0.03880000">>
            }
        ]
    }} =
        call(get, "overview" ++ Query, Auth, #{}, Config),
    {200, _, #{
        <<"attempts">> := [
            #{
                <<"first_content_ms">> := First,
                <<"cost_status">> := <<"PENDING_REVIEW">>
            }
        ]
    }} =
        call(get, "requests/" ++ integer_to_list(Other), Auth, #{}, Config),
    ?assert(is_integer(First)),
    with_database(fun(Admin) ->
        {ok, 2} = epgsql:equery(
            Admin,
            "UPDATE gatewong.attempts SET first_content_ms=\n"
            "            CASE WHEN request_id=$1 THEN 10 ELSE 110 END WHERE request_id IN ($1,$2)",
            [Id, Other]
        )
    end),
    {200, _, #{<<"first_content_samples">> := 2, <<"first_content_p95_ms">> := P95}} =
        call(get, "overview" ++ Query, Auth, #{}, Config),
    ?assert(P95 == 105),
    Url = "requests/" ++ integer_to_list(Id) ++ "/reconcile",
    Body = #{seq => 1, currency => <<"CNY">>, amount => <<"0.01">>, evidence => <<"statement-1">>},
    {400, _, _} = call(post, Url, Auth, Body#{currency => <<"USD">>}, Config),
    Parent = self(),
    spawn_link(fun() ->
        Parent !
            {repair,
                call(
                    post,
                    Url,
                    Auth,
                    Body,
                    [{client_profile, gw_catalog_probe} | Config]
                )}
    end),
    {200, _, Result} = call(post, Url, Auth, Body, Config),
    receive
        {repair, {200, _, Result}} -> ok
    after 4000 -> ct:fail(repair_race)
    end,
    ReviewPath = "reconciliation?page=1&request_id=" ++ integer_to_list(Id) ++ "&state=",
    {200, _, #{<<"total">> := 1}} = call(get, ReviewPath ++ "confirmed", Auth, #{}, Config),
    {200, _, #{<<"total">> := 0}} = call(get, ReviewPath ++ "pending", Auth, #{}, Config),
    {409, _, _} = call(post, Url, Auth, Body#{amount => <<"0">>}, Config),
    {200, _, #{<<"confirmed_amount">> := <<"0.00020000">>}} =
        call(
            post,
            "requests/" ++ integer_to_list(Other) ++ "/reconcile",
            Auth,
            Body#{amount => <<"0.0002">>, evidence => <<"statement-2">>},
            Config
        ),
    {200, _, [#{<<"spent">> := <<"0.04900000">>, <<"reserved">> := <<"0.00000000">>}]} =
        call(get, Path ++ "/budgets", Auth, #{}, Config),
    with_database(fun(Admin) ->
        {ok, _, [{1}]} = epgsql:equery(
            Admin,
            "SELECT count(*) FROM gatewong.admin_audit WHERE action='reconcile' AND object_id=$1",
            [Id]
        )
    end),
    {200, _, #{
        <<"pending_count">> := 0,
        <<"costs">> := [
            #{
                <<"confirmed_amount">> := <<"0.04900000">>,
                <<"corrected_count">> := 2
            }
        ]
    }} = call(get, "overview" ++ Query, Auth, #{}, Config),
    lists:foreach(
        fun(Group) ->
            {200, _, #{
                <<"items">> := [
                    #{
                        <<"confirmed_amount">> := <<"0.04900000">>,
                        <<"pending_count">> := 0,
                        <<"attempt_count">> := 4
                    }
                ]
            }} =
                call(get, "costs/summary" ++ Query ++ "&group_by=" ++ Group, Auth, #{}, Config)
        end,
        ["channel", "user", "key", "alias", "date"]
    ),
    {200, _, #{
        <<"attempts">> := [
            #{
                <<"confirmed_amount">> := <<"0.00020000">>,
                <<"cost_status">> := <<"CORRECTED">>
            }
        ]
    }} =
        call(get, "requests/" ++ integer_to_list(Other), Auth, #{}, Config),
    {200, _, #{<<"total">> := 4, <<"items">> := [_, _]}} =
        call(get, "requests" ++ Query ++ "&page=2&page_size=2", Auth, #{}, Config),
    verify_orphan(Config, Auth, Path, Id, Body).

%% @doc
%% 孤儿尝试用例：为中断的尝试补记账本并按对账单金额更正预算。
%% @end
verify_orphan(Config, Auth, Path, Source, Body) ->
    Data = Body#{amount => <<"0">>, evidence => <<"no-charge">>},
    Id = with_database(fun(Admin) ->
        {ok, 1, _, [{NewId}]} = epgsql:equery(
            Admin,
            "INSERT INTO gatewong.requests(key_id,owner_id,alias_id,revision)\n"
            "            SELECT key_id,owner_id,alias_id,revision FROM gatewong.requests WHERE id=$1\n"
            "            RETURNING id",
            [Source]
        ),
        NewId
    end),
    Url = "requests/" ++ integer_to_list(Id) ++ "/reconcile",
    with_database(fun(Admin) ->
        {ok, 1} = epgsql:equery(
            Admin,
            "INSERT INTO gatewong.attempts\n"
            "            (request_id,seq,channel_model_id,config_version,purchase_price,billing_mode)\n"
            "            SELECT $1,seq,channel_model_id,config_version,purchase_price,billing_mode\n"
            "            FROM gatewong.attempts WHERE request_id=$2",
            [Id, Source]
        ),
        {ok, 1} = epgsql:equery(
            Admin,
            "WITH held AS (\n"
            "            INSERT INTO gatewong.reservations(request_id,seq,key_id,currency,period,amount)\n"
            "            SELECT $1,seq,key_id,currency,period,amount FROM gatewong.reservations WHERE request_id=$2\n"
            "            RETURNING *) UPDATE gatewong.budget_buckets b SET reserved=b.reserved+h.amount FROM held h\n"
            "            WHERE b.key_id=h.key_id AND b.currency=h.currency AND b.period=h.period",
            [Id, Source]
        ),
        {404, _, _} = call(post, Url, Auth, Data, Config),
        {ok, 1} = epgsql:equery(
            Admin,
            "UPDATE gatewong.attempts SET started_at=now()-interval '6 minutes'\n"
            "            WHERE request_id=$1",
            [Id]
        )
    end),
    {200, _, #{
        <<"attempt_status">> := <<"interrupted">>, <<"confirmed_amount">> := <<"0.00000000">>
    }} =
        call(post, Url, Auth, Data, Config),
    ok = gw_ledger:settle(#{id => Id}, completed),
    {200, _, [#{<<"spent">> := <<"0.04900000">>, <<"reserved">> := <<"0.00000000">>}]} =
        call(get, Path ++ "/budgets", Auth, #{}, Config),
    with_database(fun(Admin) ->
        {ok, 1} = epgsql:equery(
            Admin,
            "UPDATE gatewong.requests\n"
            "            SET started_at='2020-02-29 16:00:00+00' WHERE id=$1",
            [Id]
        )
    end),
    Filter = "&request_id=" ++ integer_to_list(Id),
    {200, _, #{<<"request_count">> := 0}} =
        call(get, "overview?date=2020-02-29" ++ Filter, Auth, #{}, Config),
    {200, _, #{
        <<"items">> := [
            #{
                <<"group_id">> := <<"2020-03-01">>,
                <<"confirmed_amount">> := <<"0.00000000">>,
                <<"unknown_count">> := 0
            }
        ]
    }} =
        call(get, "costs?date=2020-02-29&to=2020-03-01&group_by=date" ++ Filter, Auth, #{}, Config).

%% @doc
%% 断言对话请求被限流并以指定错误码拒绝。
%% @end
assert_limited(Config, Token, Code) ->
    {429, _, Body} = chat(Config, Token, <<"plain">>, <<"code-fast">>),
    #{<<"error">> := #{<<"code">> := Code}} = json:decode(Body).

%% @doc
%% 并发抢预算：只有一个请求能拿到额度，另一个以 budget_exhausted 被拒。
%% @end
race_budget(Config, Auth, Path, Token) ->
    Port = ranch:get_port(gw_http_listener),
    Connections = [
        begin
            {ok, Conn} = gun:open({127, 0, 0, 1}, Port, #{retry => 0}),
            {ok, _} = gun:await_up(Conn),
            Conn
        end
     || _ <- [1, 2]
    ],
    Headers = [
        {<<"authorization">>, <<"Bearer ", Token/binary>>},
        {<<"content-type">>, <<"application/json">>}
    ],
    Body = json:encode(#{
        model => <<"code-fast">>, messages => [#{role => <<"user">>, content => <<"race">>}]
    }),
    try
        Refs = [{C, gun:post(C, <<"/v1/chat/completions">>, Headers, Body)} || C <- Connections],
        Handler =
            receive
                {holding, H} -> H
            after 3000 -> ct:fail(no_winner)
            end,
        Loser =
            receive
                {gun_response, C1, R1, nofin, 429, _} ->
                    {ok, Denied} = gun:await_body(C1, R1),
                    #{<<"error">> := #{<<"code">> := <<"budget_exhausted">>}} = json:decode(Denied),
                    {C1, R1};
                {holding, _} ->
                    ct:fail(double_admission)
            after 3000 -> ct:fail(missing_rejection)
            end,
        {200, _, [#{<<"reserved">> := <<"0.02100000">>}]} = call(
            get, Path ++ "/budgets", Auth, #{}, Config
        ),
        %% 已准入请求不应因新的在线请求抢光连接而无法结算。
        ResponseHeaders = gw_pool_pressure:hold([gw_db_pool], fun() ->
            Handler ! complete,
            [{Winner, Ref}] = Refs -- [Loser],
            {response, nofin, 200, Hdrs} = gun:await(Winner, Ref),
            {ok, _} = gun:await_body(Winner, Ref),
            Hdrs
        end),
        Id = binary_to_integer(proplists:get_value(<<"x-request-id">>, ResponseHeaders)),
        ok = gw_ledger:settle(#{id => Id}, interrupted),
        {200, _, [#{<<"spent">> := <<"0.01940000">>, <<"reserved">> := <<"0.00000000">>}]} =
            call(get, Path ++ "/budgets", Auth, #{}, Config)
    after
        lists:foreach(fun gun:close/1, Connections)
    end.

%% @doc
%% 任务认领用例：租约互斥、过期重领、令牌变化后执行返回 stale。
%% @end
verify_job_claim(Config, Auth) ->
    Tenant = <<"et0000000001">>,
    {401, _, _} = call(get, "jobs", [], #{}, Config),
    {ok, 0} = gw_jobs:schedule(Tenant),
    {ok, 0} = gw_jobs:schedule(Tenant),
    Parent = self(),
    Workers = [
        spawn_link(fun() ->
            receive
                go -> Parent ! {claimed, gw_jobs:claim(Tenant)}
            end
        end)
     || _ <- [1, 2]
    ],
    [W ! go || W <- Workers],
    Claims = [
        receive
            {claimed, R} -> R
        after 4000 -> ct:fail(claim_timeout)
        end
     || _ <- Workers
    ],
    [empty, {ok, Old}] = lists:sort(Claims),
    empty = gw_jobs:claim(Tenant),
    with_database(fun(C) ->
        {ok, 1} = epgsql:squery(C, "UPDATE gatewong.jobs SET lease_until=now()-interval '1 second'")
    end),
    {ok, New} = gw_jobs:claim(Tenant),
    ?assertNotEqual(maps:get(token, Old), maps:get(token, New)),
    stale = gw_jobs:execute(Old),
    {200, _, []} = call(get, "daily-reports", Auth, #{}, Config),
    <<"done">> = gw_jobs:execute(New),
    stale = gw_jobs:execute(New),
    {200, _, [#{<<"attempts">> := 2, <<"state">> := <<"done">>} = Job]} =
        call(get, "jobs", Auth, #{}, Config),
    ?assertNot(maps:is_key(<<"lease_token">>, Job)),
    {200, _, [#{<<"summary">> := #{<<"request_count">> := 0}}]} =
        call(get, "daily-reports", Auth, #{}, Config).

%% @doc
%% 巡检任务用例：探测失败进入冷却并重试三次后判为失败，成功后恢复。
%% @end
verify_probe_job(Config, Auth, AliasPath) ->
    Tenant = <<"et0000000001">>,
    {ok, 1} = gw_jobs:schedule(Tenant),
    {ok, #{kind := <<"probe">>, id := Id, version := Version} = Job} = gw_jobs:claim(Tenant),
    application:set_env(gatewong, mock_probe_code, 503),
    try
        <<"queued">> = gw_jobs:execute(Job),
        empty = gw_jobs:claim(Tenant),
        wait_catalog(fun(_) -> gw_snapshot:cooling(Id, Version) end, 40),
        {200, _, [#{<<"excluded_reason">> := <<"circuit_open">>}]} =
            call(get, AliasPath ++ "/simulate", Auth, #{}, Config),
        {200, _, #{<<"status">> := <<"active">>, <<"probe_error">> := <<"http_503">>}} =
            call(get, "channels/" ++ binary_to_list(Id), Auth, #{}, Config),
        <<"queued">> = retry_probe(Tenant),
        <<"failed">> = retry_probe(Tenant),
        empty = gw_jobs:claim(Tenant),
        {200, _, [#{<<"attempts">> := 3, <<"last_error">> := <<"http_503">>}]} =
            call(get, "jobs?state=failed", Auth, #{}, Config)
    after
        application:unset_env(gatewong, mock_probe_code)
    end,
    with_database(fun(C) ->
        {ok, 1} = epgsql:squery(
            C, "UPDATE gatewong.jobs SET job_key=job_key||':previous' WHERE kind='probe'"
        )
    end),
    {ok, 1} = gw_jobs:schedule(Tenant),
    {ok, Next} = gw_jobs:claim(Tenant),
    <<"done">> = gw_jobs:execute(Next),
    wait_catalog(fun(_) -> not gw_snapshot:cooling(Id, Version) end, 40),
    {200, _, [#{<<"eligible">> := true}]} = call(get, AliasPath ++ "/simulate", Auth, #{}, Config).

%% @doc
%% 把排队中的巡检任务改为立即可执行后认领并执行一次。
%% @end
retry_probe(Tenant) ->
    with_database(fun(C) ->
        {ok, 1} = epgsql:squery(
            C,
            "UPDATE gatewong.jobs SET run_at=now()\n"
            "            WHERE state='queued' AND run_at>now()"
        )
    end),
    {ok, Job} = gw_jobs:claim(Tenant),
    gw_jobs:execute(Job).

%% @doc
%% 日报任务用例：生成当日汇总、对账后重算并更新汇总。
%% @end
verify_daily_job(Config, Auth) ->
    Tenant = <<"et0000000001">>,
    with_database(fun(C) ->
        {ok, 1} = epgsql:squery(
            C, "UPDATE gatewong.jobs SET state='queued',attempts=0 WHERE kind='daily'"
        ),
        {ok, N} = epgsql:squery(
            C,
            "UPDATE gatewong.requests SET started_at=\n"
            "            ((now() AT TIME ZONE 'Asia/Shanghai')::date-1 + time '12:00') AT TIME ZONE 'Asia/Shanghai'"
        ),
        ?assert(N > 0)
    end),
    {ok, Job} = gw_jobs:claim(Tenant),
    <<"done">> = gw_jobs:execute(Job),
    {200, _, [#{<<"report_day">> := Day, <<"summary">> := Summary}]} =
        call(get, "daily-reports", Auth, #{}, Config),
    ?assert(maps:get(<<"attempt_count">>, Summary) > maps:get(<<"request_count">>, Summary)),
    {200, _, Summary} = call(get, "overview?date=" ++ binary_to_list(Day), Auth, #{}, Config),
    {200, _, Cases} = call(get, "reconciliation", Auth, #{}, Config),
    [Id | _] = [
        R
     || #{
            <<"request_id">> := R,
            <<"failure_reason">> := <<"http_429">>,
            <<"confirmed_amount">> := null,
            <<"seq">> := 1
        } <- Cases
    ],
    {200, _, _} = call(
        post,
        "requests/" ++ integer_to_list(Id) ++ "/reconcile",
        Auth,
        #{seq => 1, amount => <<"0.005">>, currency => <<"CNY">>, evidence => <<"daily-1">>},
        Config
    ),
    {ok, Refresh} = gw_jobs:claim(Tenant),
    <<"done">> = gw_jobs:execute(Refresh),
    {200, _, [#{<<"summary">> := Updated}]} = call(get, "daily-reports", Auth, #{}, Config),
    ?assertEqual(
        maps:get(<<"pending_count">>, Summary) - 1, maps:get(<<"pending_count">>, Updated)
    ),
    {200, _, Updated} = call(get, "overview?date=" ++ binary_to_list(Day), Auth, #{}, Config),
    empty = gw_jobs:claim(Tenant).

%% @doc
%% 调度器用例：两个调度进程并发跑任务不重复执行，且健康检查不影响 Retry-After 冷却。
%% @end
verify_schedulers(Config, Auth, AliasPath) ->
    {200, _, Before} = call(get, "daily-reports", Auth, #{}, Config),
    with_database(fun(C) ->
        {ok, 1} = epgsql:squery(
            C,
            "UPDATE gatewong.jobs SET state='queued',attempts=0,\n"
            "            finished_at=NULL WHERE kind='daily'"
        )
    end),
    application:set_env(gatewong, jobs_enabled, true),
    {ok, A} = gw_jobs:start_link(),
    {ok, B} = gw_jobs:start_link(),
    try
        wait_catalog(
            fun(_) ->
                {ok, _, [{Done}]} = gw_db:query(
                    "SELECT count(*) FROM gatewong.jobs\n"
                    "                WHERE state='done' AND attempts=1 AND (kind='daily' OR config_version=2)",
                    []
                ),
                Done =:= 2
            end,
            40
        ),
        {200, _, Before} = call(get, "daily-reports", Auth, #{}, Config),
        % 健康检查成功不得抹掉上游的 Retry-After 冷却。
        {200, _, [#{<<"excluded_reason">> := <<"circuit_open">>}]} =
            call(get, AliasPath ++ "/simulate", Auth, #{}, Config)
    after
        gen_server:stop(A),
        gen_server:stop(B),
        application:set_env(gatewong, jobs_enabled, false)
    end.

%% @doc
%% 故障恢复用例：数据库不可用而中断的流式请求由修复任务补记账本与预算。
%% @end
verify_recovery(Config, Auth, Alias, Channel) ->
    Tenant = <<"et0000000001">>,
    Data = #{project => <<"repair">>, owner_id => <<"eu0000000001">>, alias_ids => [Alias]},
    {201, _, #{<<"key">> := Token}} = call(post, "keys", Auth, Data, Config),
    Path = key_path(Token),
    budget(Config, Auth, Path, <<"CNY">>, <<"1">>),
    verify_outage(Config, Token, Auth),
    wait_catalog(fun(A) -> maps:is_key(<<"code-fast">>, A) end, 40),
    Id = binary_to_integer(crash_stream(Token)),
    with_database(fun(C) ->
        {ok, _, [{<<"running">>, <<"held">>}]} = epgsql:equery(
            C,
            "SELECT a.status,b.state FROM gatewong.attempts a JOIN gatewong.reservations b\n"
            "             USING(request_id,seq) WHERE a.request_id=$1",
            [Id]
        ),
        {ok, _, []} = epgsql:equery(C, "SELECT 1 FROM gatewong.repair_queue WHERE request_id=$1", [
            Id
        ]),
        {ok, 1} = epgsql:equery(
            C,
            "UPDATE gatewong.requests SET started_at=\n"
            "            ((now() AT TIME ZONE 'Asia/Shanghai')::date-1 + time '12:00') AT TIME ZONE 'Asia/Shanghai'\n"
            "            WHERE id=$1",
            [Id]
        ),
        {ok, 1} = epgsql:equery(
            C,
            "UPDATE gatewong.attempts SET started_at=now()-interval '6 minutes'\n"
            "            WHERE request_id=$1",
            [Id]
        )
    end),
    run_repairs(Tenant),
    {200, _, [
        #{
            <<"summary">> := #{
                <<"pending_count">> := 1,
                <<"costs">> :=
                    [#{<<"unknown_count">> := 1, <<"confirmed_amount">> := null}]
            }
        }
    ]} =
        call(get, "daily-reports", Auth, #{}, Config),
    {200, _, [#{<<"reserved">> := <<"0.02100000">>, <<"spent">> := <<"0.01940000">>}]} =
        call(get, Path ++ "/budgets", Auth, #{}, Config),
    Url = "requests/" ++ integer_to_list(Id),
    {200, _, #{
        <<"status">> := <<"interrupted">>,
        <<"attempts">> :=
            [#{<<"failure_reason">> := <<"orphaned">>, <<"cost_status">> := <<"PENDING_REVIEW">>}]
    }} =
        call(get, Url, Auth, #{}, Config),
    Line = #{
        seq => 1,
        channel_id => Channel,
        currency => <<"CNY">>,
        amount => <<"0.01">>,
        evidence => <<"bill-8-line-3">>
    },
    Import = Url ++ "/statement",
    {403, _, _} = call(post, Import, tl(Auth), Line, Config),
    {400, _, _} = call(post, Import, Auth, Line#{currency => <<"USD">>}, Config),
    {404, _, _} = call(post, Import, Auth, Line#{channel_id => Alias}, Config),
    {200, _, Result} = call(post, Import, Auth, Line, Config),
    {200, _, Result} = call(post, Import, Auth, Line, Config),
    {409, _, _} = call(post, Import, Auth, Line#{amount => <<"0">>}, Config),
    {409, _, _} = call(post, Url ++ "/reconcile", Auth, Line#{amount => <<"0">>}, Config),
    run_repairs(Tenant),
    {200, _, Result} = call(post, Import, Auth, Line, Config),
    ok = gw_ledger:settle(#{id => Id}, completed),
    run_repairs(Tenant),
    {200, _, [#{<<"reserved">> := <<"0.00000000">>, <<"spent">> := <<"0.02940000">>}]} =
        call(get, Path ++ "/budgets", Auth, #{}, Config),
    {200, _, [
        #{
            <<"summary">> := #{
                <<"pending_count">> := 0,
                <<"costs">> :=
                    [#{<<"corrected_count">> := 1, <<"confirmed_amount">> := <<"0.01000000">>}]
            }
        }
    ]} =
        call(get, "daily-reports", Auth, #{}, Config),
    with_database(fun(C) ->
        {ok, _, [{1, 2, 2}]} = epgsql:equery(
            C,
            "SELECT\n"
            "            (SELECT count(*) FROM gatewong.corrections WHERE request_id=$1),\n"
            "            (SELECT count(*) FROM gatewong.cost_entries WHERE request_id=$1),\n"
            "            (SELECT count(*) FROM gatewong.admin_audit WHERE object_id=$1::text AND action='repair_attempt')",
            [Id]
        )
    end),
    receive
        {hit, _, <<"pg-outage">>} -> ct:fail(upstream_replayed)
    after 20 -> ok
    end.

%% @doc
%% 生成修复任务并把队列里的任务全部执行完。
%% @end
run_repairs(Tenant) ->
    {ok, _} = gw_jobs:schedule(Tenant),
    drain_jobs(Tenant, 6).

%% @doc
%% 循环认领并执行任务直到队列为空，超过次数则失败。
%% @end
drain_jobs(_, 0) ->
    ct:fail(job_loop);
drain_jobs(Tenant, N) ->
    case gw_jobs:claim(Tenant) of
        empty ->
            ok;
        {ok, Job} ->
            <<"done">> = gw_jobs:execute(Job),
            stale = gw_jobs:execute(Job),
            drain_jobs(Tenant, N - 1)
    end.

%% @doc
%% 模拟数据库不可用：吊销读账号并断开连接，验证请求仍能恢复。
%% @end
verify_outage(Config, Token, Auth) ->
    Parent = self(),
    spawn_link(fun() ->
        Parent ! {outage_reply, chat(Config, Token, <<"pg-outage">>, <<"code-fast">>)}
    end),
    expect_hit(<<"mock-1">>, <<"pg-outage">>),
    Handler =
        receive
            {outage_ready, H} -> H
        after 3000 -> ct:fail(no_outage_request)
        end,
    with_database(fun(C) ->
        {ok, [], []} = epgsql:squery(C, "ALTER ROLE gatewong_test_reader NOLOGIN"),
        try
            {ok, _, [_ | _]} = epgsql:squery(
                C,
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity\n"
                "                WHERE datname=current_database() AND usename='gatewong_test_reader'"
            ),
            timer:sleep(80),
            [
                unavailable = gw_db:query(Role, "SELECT 1", [])
             || Role <- [online, admin, jobs, settlement]
            ],
            gw_snapshot:wake(),
            _ = sys:get_state(gw_snapshot),
            unavailable = gw_snapshot:current(),
            Handler ! resume,
            timer:sleep(200)
        after
            {ok, [], []} = epgsql:squery(C, "ALTER ROLE gatewong_test_reader LOGIN")
        end
    end),
    receive
        {outage_reply, Reply} ->
            {200, Headers, _} = Reply,
            check_costs(Config, Auth, Headers, <<"0.01940000">>),
            lists:foreach(
                fun(Role) ->
                    Expected = <<"gatewong_", (atom_to_binary(Role))/binary>>,
                    {ok, _, [{Expected}]} = recovered_pool_name(Role, 20)
                end,
                [online, admin, jobs, settlement, snapshot]
            )
    after 5000 -> ct:fail(outage_timeout)
    end.

%% 快照刷新每秒借用唯一连接。只在它临时占用连接时重试，连接错误仍立即失败。
recovered_pool_name(Role, Retries) ->
    case gw_db:query(Role, "SELECT current_setting('application_name')", []) of
        busy when Role =:= snapshot, Retries > 0 ->
            timer:sleep(10),
            recovered_pool_name(Role, Retries - 1);
        Result ->
            Result
    end.

%% @doc
%% 制造一次流式请求并杀掉网关侧的守护进程与属主，返回请求 ID。
%% @end
crash_stream(Token) ->
    {ok, Conn} = gun:open({127, 0, 0, 1}, ranch:get_port(gw_http_listener), #{retry => 0}),
    {ok, _} = gun:await_up(Conn),
    Headers = [
        {<<"authorization">>, <<"Bearer ", Token/binary>>},
        {<<"content-type">>, <<"application/json">>}
    ],
    Payload = #{
        model => <<"code-fast">>,
        stream => true,
        messages => [#{role => <<"user">>, content => <<"cancel">>}]
    },
    Ref = gun:post(Conn, <<"/v1/chat/completions">>, Headers, json:encode(Payload)),
    {response, nofin, 200, H} = gun:await(Conn, Ref),
    {data, nofin, _} = gun:await(Conn, Ref),
    receive
        {streaming, _} -> ok
    after 3000 -> ct:fail(no_stream)
    end,
    [Guard] = [
        P
     || P <- processes(),
        process_info(P, current_function) =:= {current_function, {gw_pipeline, watch, 3}}
    ],
    {monitors, [{process, Owner}]} = process_info(Guard, monitors),
    lists:foreach(
        fun(P) ->
            M = monitor(process, P),
            exit(P, kill),
            receive
                {'DOWN', M, process, P, killed} -> ok
            after 2000 -> ct:fail(not_killed)
            end
        end,
        [Guard, Owner]
    ),
    gun:close(Conn),
    proplists:get_value(<<"x-request-id">>, H).

%% @doc 用单独的硬预算密钥跑混合压力，避免污染其它用例的预算断言。
verify_pool_pressure(Config, Auth, Alias) ->
    Data = #{project => <<"pool-stress">>, owner_id => <<"eu0000000001">>, alias_ids => [Alias]},
    {201, _, #{<<"key">> := Token}} = call(post, "keys", Auth, Data, Config),
    "keys/" ++ Id = Path = key_path(Token),
    budget(Config, Auth, Path, <<"CNY">>, <<"1000">>),
    Overview = fun() -> call(get, "overview", Auth, #{}, Config) end,
    with_database(fun(C) -> gw_pool_pressure:run(Token, list_to_binary(Id), Overview, C) end),
    {200, _, _} = Overview().

verify_batch_models(Config, Auth) ->
    {200, _, Models} = call(get, "channel-models", Auth, #{}, Config),
    {200, _, Channels} = call(get, "channels", Auth, #{}, Config),
    true = length(Channels) > 1,
    lists:foreach(
        fun(#{<<"id">> := C}) ->
            Expected = [M || #{<<"channel_id">> := K} = M <- Models, K =:= C],
            {200, _, Expected} = call(
                get, "channels/" ++ binary_to_list(C) ++ "/models", Auth, #{}, Config
            )
        end,
        Channels
    ).

verify_bill_pages(Config, Auth, Id) ->
    {400, _, _} = call(get, "reconciliation?page=0", Auth, #{}, Config),
    {400, _, _} = call(get, "costs/details?page=1&page_size=101", Auth, #{}, Config),
    with_database(fun(Db) ->
        {ok, 205} = epgsql:equery(
            Db,
            "WITH added AS (INSERT INTO gatewong.attempts(request_id,seq,channel_model_id,config_version,status,finished_at)"
            " SELECT request_id,n,channel_model_id,config_version,'failed',now() FROM gatewong.attempts"
            " CROSS JOIN generate_series(1001,1205) n WHERE request_id=$1 AND seq=1 RETURNING request_id,seq)"
            " INSERT INTO gatewong.cost_entries(request_id,seq,kind,status,amount)"
            " SELECT request_id,seq,'purchase','PENDING_REVIEW',1234567890.00000001 FROM added",
            [Id]
        ),
        try
            lists:foreach(
                fun(Path) ->
                    Prefix =
                        Path ++ "?request_id=" ++ integer_to_list(Id) ++ "&page_size=100&page=",
                    Pages = [
                        begin
                            {200, _, #{<<"total">> := Total, <<"items">> := Items}} =
                                call(get, Prefix ++ P, Auth, #{}, Config),
                            true = Total >= 205,
                            Items
                        end
                     || P <- ["1", "2", "3", "4"]
                    ],
                    [100, 100, _, 0] = lists:map(fun length/1, Pages),
                    Rows = lists:append(Pages),
                    lists:seq(1001, 1205) =:=
                        lists:sort([N || #{<<"seq">> := N} <- Rows, N >= 1001]) orelse
                        ct:fail(pagination),
                    [Sample | _] = [R || #{<<"seq">> := 1205} = R <- Rows],
                    <<"1234567890.00000001">> = maps:get(
                        <<"amount">>, Sample, maps:get(<<"original_amount">>, Sample, null)
                    )
                end,
                ["reconciliation", "costs/details"]
            )
        after
            {ok, 205} = epgsql:equery(
                Db, "DELETE FROM gatewong.cost_entries WHERE request_id=$1 AND seq>=1001", [Id]
            ),
            {ok, 205} = epgsql:equery(
                Db, "DELETE FROM gatewong.attempts WHERE request_id=$1 AND seq>=1001", [Id]
            )
        end
    end).
