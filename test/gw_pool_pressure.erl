%%% @doc 临时 PostgreSQL 环境下的池隔离与混合流量回归。
-module(gw_pool_pressure).
-export([run/4, hold/2]).

%% @doc 逐个取走全部空闲连接，测试结束或断言失败均归还。
hold([], Fun) ->
    Fun();
hold([Pool | Rest] = Pools, Fun) ->
    case poolboy:checkout(Pool, false) of
        full ->
            hold(Rest, Fun);
        Worker ->
            try
                hold(Pools, Fun)
            after
                poolboy:checkin(Pool, Worker)
            end
    end.

run(Token, Key, Overview, Admin) ->
    Rounds = list_to_integer(os:getenv("GW_STRESS_ROUNDS", "5")),
    true = Rounds >= 1 andalso Rounds =< 100,
    Tenant = <<"et0000000001">>,
    %% 业务池互相不可借用，管理鉴权、任务领取在各自池满时快速失败。
    hold([gw_admin_pool], fun() ->
        {503, _, _} = Overview(),
        {ok, _, [{1}]} = gw_db:query(jobs, "SELECT 1", [])
    end),
    hold([gw_jobs_pool], fun() ->
        unavailable = gw_jobs:claim(Tenant),
        {200, _, _} = Overview()
    end),
    hold([gw_db_pool], fun() ->
        {200, _, _} = Overview(),
        {ok, _, [{1}]} = gw_db:query(settlement, "SELECT 1", []),
        {503, _, _} = request(Token, false)
    end),
    Start = erlang:monotonic_time(millisecond),
    FirstWave = blocked_queries(Admin, Token),
    More = hold([gw_admin_pool, gw_jobs_pool], fun() ->
        lists:append([wave(Token) || _ <- lists:seq(2, Rounds)])
    end),
    Samples = FirstWave ++ More,
    Duration = erlang:monotonic_time(millisecond) - Start,
    Count = 12 * Rounds,
    Count = length(lists:usort([Id || {Id, _} <- Samples])),
    Times = lists:sort([Ms || {_, Ms} <- Samples]),
    ct:pal(
        "P15 ~B calls, concurrency 12, elapsed ~B ms, p95 ~B ms, max ~B ms",
        [Count, Duration, lists:nth((Count * 95 + 99) div 100, Times), lists:last(Times)]
    ),
    %% 重复收尾后，采购额、桶支出与模拟上游用量必须精确一致。
    [{First, _} | _] = Samples,
    ok = gw_ledger:settle(#{id => First}, interrupted),
    Expected = Rounds * 6 * (1940000 + 14000),
    {ok, _, [{Count, Count, Expected, Expected, true}]} = gw_db:query(
        "SELECT count(*),count(DISTINCT r.id),(sum(c.amount)*100000000)::bigint,\n"
        "            (b.spent*100000000)::bigint,b.reserved=0\n"
        "         FROM gatewong.requests r JOIN gatewong.cost_entries c ON c.request_id=r.id\n"
        "         JOIN gatewong.reservations h USING(request_id,seq)\n"
        "         JOIN gatewong.budget_buckets b ON b.key_id=h.key_id AND b.currency=h.currency AND b.period=h.period\n"
        "         WHERE r.key_id=$1 AND r.status='completed' AND h.state='settled'\n"
        "            AND c.kind='purchase' AND c.status='PRICED' GROUP BY b.spent,b.reserved",
        [Key]
    ),
    ok.

%% @doc 一轮建立 12 个独立客户端，普通和 SSE 各半。
wave(Token) ->
    Parent = self(),
    Clients = [
        spawn_link(fun() ->
            T = erlang:monotonic_time(millisecond),
            {200, H, Body} = request(Token, N rem 2 =:= 0),
            case N rem 2 of
                0 -> {_, _} = binary:match(Body, <<"data: [DONE]">>);
                1 -> #{<<"choices">> := [_ | _]} = json:decode(Body)
            end,
            Id = binary_to_integer(proplists:get_value(<<"x-request-id">>, H)),
            Parent ! {sample, self(), Id, erlang:monotonic_time(millisecond) - T}
        end)
     || N <- lists:seq(1, 12)
    ],
    [
        receive
            {sample, Pid, Id, Ms} -> {Id, Ms}
        after 8000 -> ct:fail(stress_timeout)
        end
     || Pid <- Clients
    ].

request(Token, Stream) ->
    {ok, C} = gun:open({127, 0, 0, 1}, ranch:get_port(gw_http_listener), #{retry => 0}),
    try
        {ok, _} = gun:await_up(C),
        H = [
            {<<"authorization">>, <<"Bearer ", Token/binary>>},
            {<<"content-type">>, <<"application/json">>}
        ],
        Text =
            case Stream of
                true -> <<"stress">>;
                false -> <<"plain">>
            end,
        Payload = #{
            model => <<"code-fast">>,
            stream => Stream,
            messages => [#{role => <<"user">>, content => Text}]
        },
        Ref = gun:post(C, <<"/v1/chat/completions">>, H, json:encode(Payload)),
        {response, nofin, Status, Headers} = gun:await(C, Ref),
        {ok, Body} = gun:await_body(C, Ref),
        {Status, Headers, Body}
    after
        gun:close(C)
    end.

%% @doc 用临时库的独占咨询锁精确阻塞四条真实 SQL，避免依赖固定 sleep 时间。
blocked_queries(Admin, Token) ->
    Parent = self(),
    {ok, _, [_]} = epgsql:equery(Admin, "SELECT pg_advisory_lock(1515)", []),
    Clients = [
        spawn_link(fun() ->
            Result = gw_db:query(Role, "SELECT pg_advisory_xact_lock_shared(1515)", []),
            Parent ! {slow_query, self(), Result}
        end)
     || Role <- [admin, admin, jobs, jobs]
    ],
    Samples =
        try
            wait_for_queries(Admin, 100),
            Samples0 = wave(Token),
            {full, 0, 0, 2} = poolboy:status(gw_admin_pool),
            {full, 0, 0, 2} = poolboy:status(gw_jobs_pool),
            Samples0
        after
            {ok, _, [{true}]} = epgsql:equery(Admin, "SELECT pg_advisory_unlock(1515)", [])
        end,
    [
        receive
            {slow_query, P, Result} -> {ok, _, [_]} = Result
        after 3500 -> ct:fail(slow_query_timeout)
        end
     || P <- Clients
    ],
    Samples.

wait_for_queries(_, 0) ->
    ct:fail(missing_slow_queries);
wait_for_queries(Admin, N) ->
    {ok, _, Rows} = epgsql:equery(
        Admin,
        "SELECT application_name,count(*) FROM pg_stat_activity\n"
        "        WHERE datname=current_database() AND wait_event='advisory'\n"
        "        AND application_name IN ('gatewong_admin','gatewong_jobs') GROUP BY 1 ORDER BY 1",
        []
    ),
    case Rows of
        [{<<"gatewong_admin">>, 2}, {<<"gatewong_jobs">>, 2}] ->
            ok;
        _ ->
            timer:sleep(10),
            wait_for_queries(Admin, N - 1)
    end.
