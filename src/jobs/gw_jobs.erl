%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 后台任务调度：生成巡检与日报任务、租约认领、执行并在同一事务里落定状态。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_jobs).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gen_server).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([start_link/0, schedule/1, claim/1, execute/1]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 启动任务调度进程；应用配置 jobs_enabled 为 false 时返回 ignore，不启动。
%% @end
start_link() ->
    case application:get_env(gatewong, jobs_enabled, true) of
        true -> gen_server:start_link(?MODULE, [], []);
        false -> ignore
    end.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 初始化后立刻给自己发 schedule 与 work 两条消息，启动两条轮询循环。
%% @end
init([]) ->
    self() ! schedule,
    self() ! work,
    {ok, undefined}.

%% @doc
%% 轮询循环：处理 schedule 与 work 两种事件。
%% 每个事件执行完按返回值排定下一次触发；身份配置缺失时统一按 20 秒重试，其它消息忽略。
%% @end
handle_info(Event, State) when Event =:= schedule; Event =:= work ->
    Delay =
        case gw_admin_auth:identity_config() of
            {ok, Tenant, _} -> tick(Event, Tenant);
            _ -> 20000
        end,
    erlang:send_after(Delay, self(), Event),
    {noreply, State};
handle_info(_, State) ->
    {noreply, State}.

%% @doc
%% 本模块不对外提供同步调用，一律回 unsupported。
%% @end
handle_call(_, _, State) -> {reply, unsupported, State}.

%% @doc
%% 本模块不处理异步消息，原样保留状态。
%% @end
handle_cast(_, State) -> {noreply, State}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 执行一次轮询事件并返回距下次触发的毫秒数。
%% 两个字句分别处理：schedule 生成任务后固定 20 秒；
%% work 认领到任务就立刻执行并 10 毫秒后再取，没任务则 1 秒后再取。
%% @end
tick(schedule, Tenant) ->
    schedule(Tenant),
    20000;
tick(work, Tenant) ->
    case claim(Tenant) of
        {ok, Job} ->
            execute(Job),
            10;
        _ ->
            1000
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 生成到期的任务：修复任务、日报任务与渠道巡检任务，已存在的按规则重新排队。
%% 槽位、租约到期与重试截止全部使用数据库时钟，保证多节点判断一致。
%% @end
schedule(Tenant) ->
    Sql =
        "WITH days AS (\n"
        "        SELECT (now() AT TIME ZONE 'Asia/Shanghai')::date-1 AS yesterday,\n"
        "          (SELECT max(report_day) FROM gatewong.jobs WHERE tenant_id=$1 AND kind='daily') AS latest\n"
        "    ), repairs AS (\n"
        "        INSERT INTO gatewong.jobs(tenant_id,job_key,kind)\n"
        "        SELECT $1,'repair','repair' WHERE EXISTS\n"
        "            (SELECT 1 FROM gatewong.repair_queue WHERE tenant_id=$1)\n"
        "        ON CONFLICT(tenant_id,job_key) DO UPDATE SET state='queued',attempts=0,\n"
        "            run_at=now(),finished_at=NULL,last_error=NULL\n"
        "        WHERE gatewong.jobs.state='done' OR (gatewong.jobs.state='failed'\n"
        "            AND gatewong.jobs.finished_at < now()-interval '5 minutes')\n"
        "    ), prune AS (\n"
        "        DELETE FROM gatewong.jobs WHERE tenant_id=$1 AND job_key IN (\n"
        "            SELECT job_key FROM gatewong.jobs WHERE tenant_id=$1 AND kind='probe'\n"
        "              AND state IN ('done','failed') AND finished_at<now()-interval '7 days'\n"
        "            ORDER BY finished_at FOR UPDATE SKIP LOCKED LIMIT 500)\n"
        "    ), daily AS (\n"
        "        INSERT INTO gatewong.jobs(tenant_id,job_key,kind,report_day)\n"
        "        SELECT $1,'daily:'||to_char(yesterday-n,'YYYY-MM-DD'),'daily',yesterday-n\n"
        "        FROM days CROSS JOIN LATERAL generate_series(0,least(30,coalesce(yesterday-latest-1,0))) n\n"
        "        ON CONFLICT DO NOTHING\n"
        "    )\n"
        "    INSERT INTO gatewong.jobs(tenant_id,job_key,kind,channel_id,config_version)\n"
        "    SELECT $1,'probe:'||id||':'||config_version||':'||floor(extract(epoch FROM now())/300),\n"
        "           'probe',id,config_version FROM gatewong.channels\n"
        "    WHERE status='active' AND verified_version=config_version ORDER BY id ON CONFLICT DO NOTHING",
    gw_db:query(jobs, Sql, [Tenant]).

%% @doc
%% 认领一个到期任务：先把租约过期且已重试 3 次的任务判为失败，
%% 再取一个可执行任务并写入 30 秒租约。返回 {ok, 任务映射}、empty 或 unavailable。
%% @end
claim(Tenant) ->
    Token = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
    Sql =
        "WITH exhausted AS (\n"
        "        UPDATE gatewong.jobs SET state='failed',last_error='lease_expired',finished_at=now(),\n"
        "            lease_token=NULL,lease_until=NULL\n"
        "        WHERE tenant_id=$1 AND state='running' AND lease_until<=now() AND attempts>=3\n"
        "    ), due AS (\n"
        "        SELECT job_key FROM gatewong.jobs WHERE tenant_id=$1 AND attempts<3 AND\n"
        "          ((state='queued' AND run_at<=now()) OR (state='running' AND lease_until<=now()))\n"
        "        ORDER BY run_at,job_key FOR UPDATE SKIP LOCKED LIMIT 1\n"
        "    )\n"
        "    UPDATE gatewong.jobs j SET state='running',lease_token=$2,lease_until=now()+interval '30 seconds',\n"
        "        attempts=attempts+1 FROM due WHERE j.tenant_id=$1 AND j.job_key=due.job_key\n"
        "    RETURNING j.job_key,j.kind,j.channel_id,j.config_version,j.report_day",
    case gw_db:query(jobs, Sql, [Tenant, Token]) of
        {ok, 1, _, [{Key, Kind, Id, Version, Day}]} ->
            {ok, #{
                tenant => Tenant,
                key => Key,
                token => Token,
                kind => Kind,
                id => Id,
                version => Version,
                day => Day
            }};
        {ok, 0, _, []} ->
            empty;
        _ ->
            unavailable
    end.

%% @doc
%% 执行一个已认领的任务，并把结果与最终状态在同一事务里落定。
%% 事务因租约失效而回滚时返回 stale；修复任务失败时补记一次失败结果。
%% @end
execute(Job) ->
    Result =
        try
            perform(Job)
        catch
            _:_ -> {error, <<"execution_failed">>}
        end,
    case gw_db:transaction(jobs, fun(Conn) -> commit(Conn, Job, Result) end) of
        {rollback, stale} ->
            stale;
        {rollback, _} when Result =:= repair ->
            gw_db:transaction(jobs, fun(Conn) -> commit(Conn, Job, {error, <<"repair_failed">>}) end);
        {rollback, _} ->
            unavailable;
        Status ->
            Status
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 按任务类型执行具体工作，三个字句分别处理：修复、日报聚合、渠道巡检。
%% 日报通过报表查询取当天概览，巡检在租约仍然有效的前提下探测渠道。
%% @end
perform(#{kind := <<"repair">>}) ->
    repair;
perform(#{kind := <<"daily">>, tenant := Tenant, day := Day}) ->
    {Sql, Params} = gw_reports:query(overview, Tenant, #{<<"date">> => Day}),
    {ok, _, [{Summary}]} = gw_db:query(
        jobs, ["SELECT row_to_json(t)::text FROM (", Sql, ") t"], Params
    ),
    {daily, Summary};
perform(#{
    kind := <<"probe">>, id := Id, version := Version, tenant := Tenant, key := Key, token := Token
}) ->
    Sql =
        "SELECT base_url,secret_ciphertext,secret_nonce,secret_key_version,probe_generation,protocol\n"
        "        FROM gatewong.channels WHERE id=$1 AND config_version=$2 AND verified_version=$2 AND status='active'\n"
        "          AND EXISTS (SELECT 1 FROM gatewong.jobs WHERE tenant_id=$3 AND job_key=$4\n"
        "                      AND lease_token=$5 AND lease_until>now())",
    case gw_db:query(jobs, Sql, [Id, Version, Tenant, Key, Token]) of
        {ok, _, []} ->
            skipped;
        {ok, _, [{Url, Cipher, Nonce, KeyVersion, Generation, Protocol}]} ->
            {probe, Generation,
                gw_catalog:check_upstream(Id, Url, Cipher, Nonce, KeyVersion, Protocol)};
        _ ->
            {error, <<"unavailable">>}
    end.

%% @doc
%% 在租约行锁内落定任务结果与最终状态。
%% 租约行锁下不做 HTTP 请求与报表聚合；若提交时令牌已变或租约已过期，
%% 结果与最终状态会一起回滚，并抛 stale。
%% @end
commit(Conn, #{tenant := Tenant, key := Key, token := Token} = Job, Result) ->
    Params = [Tenant, Key, Token],
    Lock =
        "SELECT 1 FROM gatewong.jobs WHERE tenant_id=$1 AND job_key=$2\n"
        "            AND lease_token=$3 AND lease_until>clock_timestamp() FOR UPDATE",
    case epgsql:equery(Conn, Lock, Params) of
        {ok, _, [{1}]} -> ok;
        {ok, _, []} -> throw(stale)
    end,
    Error = persist(Conn, Job, Result),
    Sql =
        "UPDATE gatewong.jobs SET lease_token=NULL,lease_until=NULL,last_error=$4,\n"
        "        state=CASE WHEN $4::text IS NULL THEN 'done' WHEN attempts>=3 THEN 'failed' ELSE 'queued' END,\n"
        "        finished_at=CASE WHEN $4 IS NULL OR attempts>=3 THEN now() END,\n"
        "        run_at=CASE WHEN $4 IS NOT NULL AND attempts<3 THEN now()+interval '10 seconds'*attempts ELSE run_at END\n"
        "        WHERE tenant_id=$1 AND job_key=$2 AND lease_token=$3 AND lease_until>clock_timestamp() RETURNING state",
    case epgsql:equery(Conn, Sql, Params ++ [Error]) of
        {ok, 1, _, [{Status}]} -> Status;
        {ok, 0, _, []} -> throw(stale)
    end.

%% @doc
%% 把任务结果写进各自的表，返回需要记录的错误文本（成功时为 null）。
%% 五个字句分别处理：修复（跑孤儿修复）、日报（写入当日汇总）、巡检（更新渠道探测结果并通知刷新快照）、
%% 跳过、以及执行出错。
%% @end
persist(Conn, #{tenant := Tenant}, repair) ->
    gw_recovery:scan(Conn, Tenant),
    null;
persist(Conn, #{tenant := Tenant, day := Day}, {daily, Summary}) ->
    {ok, _} = epgsql:equery(
        Conn,
        "INSERT INTO gatewong.daily_reports(tenant_id,report_day,summary)\n"
        "        VALUES ($1,$2,$3::text::jsonb) ON CONFLICT(tenant_id,report_day) DO UPDATE\n"
        "        SET summary=excluded.summary,generated_at=now()\n"
        "        WHERE gatewong.daily_reports.summary IS DISTINCT FROM excluded.summary",
        [Tenant, Day, Summary]
    ),
    null;
persist(Conn, #{id := Id, version := Version}, {probe, Generation, Error}) ->
    Sql =
        "UPDATE gatewong.channels SET tested_at=now(),probe_error=$4,\n"
        "        probe_until=CASE WHEN $4::text IS NOT NULL THEN now()+interval '30 seconds' END\n"
        "        WHERE id=$1 AND config_version=$2 AND probe_generation=$3 AND status='active' AND verified_version=$2",
    case epgsql:equery(Conn, Sql, [Id, Version, Generation, Error]) of
        {ok, 1} ->
            {ok, _, _} = epgsql:equery(Conn, "SELECT pg_notify('gatewong_snapshot','')", []),
            Error;
        {ok, 0} ->
            null
    end;
persist(_, _, skipped) ->
    null;
persist(_, _, {error, Reason}) ->
    Reason.
