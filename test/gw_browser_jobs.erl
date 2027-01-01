%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @doc
%%% 浏览器联调的后台任务夹具。仅在独立临时库中调整业务日和任务到期时间。
%%% 日报、探测结果、错误和尝试次数均由 gw_jobs 写入。
%%% @end
%%%-------------------------------------------------------------------
-module(gw_browser_jobs).
-export([step/2]).

-define(TENANT, <<"et0000000001">>).

step(<<"schedule">>, Db) ->
    %% 保留真实调用的用量、价格、首字延迟与顺序，模拟已经跨过上海午夜。
    {ok, 5} = epgsql:squery(
        Db,
        "UPDATE gatewong.requests SET started_at=((now() AT TIME ZONE 'Asia/Shanghai')::date"
        " - 1 + time '12:00' + id * interval '1 second') AT TIME ZONE 'Asia/Shanghai'"
    ),
    {ok, 2} = gw_jobs:schedule(?TENANT),
    %% 将主渠道首次巡检放入上一时槽，重试和失败历史始终保留同一个任务键。
    {ok, 1} = epgsql:squery(
        Db,
        "UPDATE gatewong.jobs j SET job_key='probe:'||j.channel_id||':'||j.config_version||':'||"
        " (floor(extract(epoch FROM j.run_at)/300)-1) FROM gatewong.channels c"
        " WHERE c.id=j.channel_id AND c.name='Local channel' AND j.kind='probe' AND j.state='queued'"
    ),
    {ok, #{kind := <<"daily">>} = Daily} = gw_jobs:claim(?TENANT),
    <<"done">> = gw_jobs:execute(Daily),
    stale = gw_jobs:execute(Daily),
    {ok, _, [{Primary}]} = epgsql:squery(
        Db, "SELECT id FROM gatewong.channels WHERE name='Local channel'"
    ),
    lists:foreach(
        fun(_) ->
            {ok, #{kind := <<"probe">>, id := Id} = Probe} = gw_jobs:claim(?TENANT),
            case Id of
                Primary -> <<"queued">> = fail_probe(Probe);
                _ -> <<"done">> = gw_jobs:execute(Probe)
            end
        end,
        [1, 2]
    ),
    check_backoff(Db, 1);
step(<<"retry">>, Db) ->
    <<"queued">> = retry(Db),
    check_backoff(Db, 2);
step(<<"exhaust">>, Db) ->
    <<"failed">> = retry(Db),
    empty = gw_jobs:claim(?TENANT);
step(<<"recover">>, Db) ->
    %% 由调度器生成本时槽的任务。相同日报不得改写时间或内容。
    Before = daily(Db),
    {ok, 1} = epgsql:squery(
        Db,
        "UPDATE gatewong.jobs SET state='queued',attempts=0,finished_at=NULL WHERE kind='daily' AND state='done'"
    ),
    run_scheduler(Db),
    Before = daily(Db),
    {ok, _, [{<<"2">>}]} = epgsql:squery(
        Db,
        "SELECT count(*) FROM gatewong.channels WHERE status='active' AND probe_error IS NULL AND probe_until IS NULL"
    );
step(<<"recompute">>, Db) ->
    %% 必须由真实冲正触发器重排同一个任务。
    {ok, _, [{<<"queued">>, <<"0">>}]} = epgsql:squery(
        Db,
        "SELECT state,attempts FROM gatewong.jobs WHERE kind='daily'"
    ),
    {Id, Generated, _} = daily(Db),
    run_scheduler(Db),
    {Id, Updated, _} = daily(Db),
    true = Generated =/= Updated,
    {ok, _, [{<<"0">>, <<"3">>}]} = epgsql:squery(
        Db,
        "SELECT summary->>'pending_count',summary->'costs'->0->>'corrected_count' FROM gatewong.daily_reports"
    ).

daily(Db) ->
    {ok, _, [Row]} = epgsql:squery(
        Db, "SELECT id,generated_at,summary FROM gatewong.daily_reports"
    ),
    Row.

fail_probe(Job) ->
    application:set_env(gatewong, mock_probe_code, 503),
    try
        gw_jobs:execute(Job)
    after
        application:unset_env(gatewong, mock_probe_code)
    end.

check_backoff(Db, Attempts) ->
    {ok, _, [{Attempts, true}]} = epgsql:equery(
        Db,
        "SELECT j.attempts,j.run_at=c.tested_at+interval '10 seconds'*j.attempts"
        " AND j.last_error='http_503' AND c.probe_error=j.last_error AND c.probe_until>now()"
        " FROM gatewong.jobs j JOIN gatewong.channels c ON c.id=j.channel_id"
        " WHERE j.state='queued' AND j.kind='probe'",
        []
    ),
    empty = gw_jobs:claim(?TENANT).

retry(Db) ->
    {ok, 1} = epgsql:squery(
        Db,
        "UPDATE gatewong.jobs SET run_at=now() WHERE kind='probe' AND state='queued'"
    ),
    {ok, #{kind := <<"probe">>} = Job} = gw_jobs:claim(?TENANT),
    fail_probe(Job).

run_scheduler(Db) ->
    application:set_env(gatewong, jobs_enabled, true),
    try
        {ok, Pid} = gw_jobs:start_link(),
        try
            wait_done(Db, 200)
        after
            gen_server:stop(Pid)
        end
    after
        application:set_env(gatewong, jobs_enabled, false)
    end.

wait_done(_, 0) ->
    ct:fail(browser_jobs_timeout);
wait_done(Db, N) ->
    case
        epgsql:squery(Db, "SELECT count(*) FROM gatewong.jobs WHERE state IN ('queued','running')")
    of
        {ok, _, [{<<"0">>}]} ->
            ok;
        {ok, _, [_]} ->
            timer:sleep(20),
            wait_done(Db, N - 1)
    end.
