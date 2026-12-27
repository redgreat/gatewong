-module(gw_jobs).
-behaviour(gen_server).
-export([start_link/0, schedule/1, claim/1, execute/1]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).

start_link() ->
    case application:get_env(gatewong, jobs_enabled, true) of
        true -> gen_server:start_link(?MODULE, [], []);
        false -> ignore
    end.

init([]) ->
    self() ! schedule,
    self() ! work,
    {ok, undefined}.

handle_info(Event, State) when Event =:= schedule; Event =:= work ->
    Delay = case gw_admin_auth:identity_config() of
        {ok,Tenant,_} -> tick(Event, Tenant);
        _ -> 20000
    end,
    erlang:send_after(Delay, self(), Event),
    {noreply, State};
handle_info(_, State) -> {noreply, State}.
handle_call(_, _, State) -> {reply, unsupported, State}.
handle_cast(_, State) -> {noreply, State}.

tick(schedule, Tenant) ->
    schedule(Tenant),
    20000;
tick(work, Tenant) ->
    case claim(Tenant) of
        {ok, Job} -> execute(Job), 10;
        _ -> 1000
    end.

%% Use the database clock for slots, lease expiry and retry deadlines on every node.
schedule(Tenant) ->
    Sql = "WITH days AS (
        SELECT (now() AT TIME ZONE 'Asia/Shanghai')::date-1 AS yesterday,
          (SELECT max(report_day) FROM gatewong.jobs WHERE tenant_id=$1 AND kind='daily') AS latest
    ), repairs AS (
        INSERT INTO gatewong.jobs(tenant_id,job_key,kind)
        SELECT $1,'repair','repair' WHERE EXISTS
            (SELECT 1 FROM gatewong.repair_queue WHERE tenant_id=$1)
        ON CONFLICT(tenant_id,job_key) DO UPDATE SET state='queued',attempts=0,
            run_at=now(),finished_at=NULL,last_error=NULL
        WHERE gatewong.jobs.state='done' OR (gatewong.jobs.state='failed'
            AND gatewong.jobs.finished_at < now()-interval '5 minutes')
    ), prune AS (
        DELETE FROM gatewong.jobs WHERE tenant_id=$1 AND job_key IN (
            SELECT job_key FROM gatewong.jobs WHERE tenant_id=$1 AND kind='probe'
              AND state IN ('done','failed') AND finished_at<now()-interval '7 days'
            ORDER BY finished_at FOR UPDATE SKIP LOCKED LIMIT 500)
    ), daily AS (
        INSERT INTO gatewong.jobs(tenant_id,job_key,kind,report_day)
        SELECT $1,'daily:'||to_char(yesterday-n,'YYYY-MM-DD'),'daily',yesterday-n
        FROM days CROSS JOIN LATERAL generate_series(0,least(30,coalesce(yesterday-latest-1,0))) n
        ON CONFLICT DO NOTHING
    )
    INSERT INTO gatewong.jobs(tenant_id,job_key,kind,channel_id,config_version)
    SELECT $1,'probe:'||id||':'||config_version||':'||floor(extract(epoch FROM now())/300),
           'probe',id,config_version FROM gatewong.channels
    WHERE status='active' AND verified_version=config_version ORDER BY id ON CONFLICT DO NOTHING",
    gw_db:query(Sql, [Tenant]).

claim(Tenant) ->
    Token = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
    Sql = "WITH exhausted AS (
        UPDATE gatewong.jobs SET state='failed',last_error='lease_expired',finished_at=now(),
            lease_token=NULL,lease_until=NULL
        WHERE tenant_id=$1 AND state='running' AND lease_until<=now() AND attempts>=3
    ), due AS (
        SELECT job_key FROM gatewong.jobs WHERE tenant_id=$1 AND attempts<3 AND
          ((state='queued' AND run_at<=now()) OR (state='running' AND lease_until<=now()))
        ORDER BY run_at,job_key FOR UPDATE SKIP LOCKED LIMIT 1
    )
    UPDATE gatewong.jobs j SET state='running',lease_token=$2,lease_until=now()+interval '30 seconds',
        attempts=attempts+1 FROM due WHERE j.tenant_id=$1 AND j.job_key=due.job_key
    RETURNING j.job_key,j.kind,j.channel_id,j.config_version,j.report_day",
    case gw_db:query(Sql, [Tenant,Token]) of
        {ok,1,_,[{Key,Kind,Id,Version,Day}]} ->
            {ok, #{tenant=>Tenant,key=>Key,token=>Token,kind=>Kind,id=>Id,version=>Version,day=>Day}};
        {ok,0,_,[]} -> empty;
        _ -> unavailable
    end.

execute(Job) ->
    Result = try perform(Job) catch _:_ -> {error, <<"execution_failed">>} end,
    case gw_db:transaction(fun(Conn) -> commit(Conn, Job, Result) end) of
        {rollback, stale} -> stale;
        {rollback, _} when Result =:= repair ->
            gw_db:transaction(fun(Conn) -> commit(Conn,Job,{error,<<"repair_failed">>}) end);
        {rollback, _} -> unavailable;
        Status -> Status
    end.

perform(#{kind:= <<"repair">>}) -> repair;
perform(#{kind:= <<"daily">>, tenant:=Tenant, day:=Day}) ->
    {Sql,Params} = gw_reports:query(overview, Tenant, #{<<"date">> => Day}),
    {ok,_,[{Summary}]} = gw_db:query(["SELECT row_to_json(t)::text FROM (",Sql,") t"], Params),
    {daily, Summary};
perform(#{kind:= <<"probe">>, id:=Id, version:=Version,tenant:=Tenant,key:=Key,token:=Token}) ->
    Sql = "SELECT base_url,secret_ciphertext,secret_nonce,secret_key_version,probe_generation,protocol
        FROM gatewong.channels WHERE id=$1 AND config_version=$2 AND verified_version=$2 AND status='active'
          AND EXISTS (SELECT 1 FROM gatewong.jobs WHERE tenant_id=$3 AND job_key=$4
                      AND lease_token=$5 AND lease_until>now())",
    case gw_db:query(Sql, [Id,Version,Tenant,Key,Token]) of
        {ok,_,[]} -> skipped;
        {ok,_,[{Url,Cipher,Nonce,KeyVersion,Generation,Protocol}]} ->
            {probe, Generation, gw_catalog:check_upstream(Id,Url,Cipher,Nonce,KeyVersion,Protocol)};
        _ -> {error, <<"unavailable">>}
    end.

%% No HTTP or report aggregation under the lease row lock. Both the result and the
%% final state roll back if the token changed or the lease expired during commit.
commit(Conn, #{tenant:=Tenant,key:=Key,token:=Token}=Job, Result) ->
    Params = [Tenant,Key,Token],
    Lock = "SELECT 1 FROM gatewong.jobs WHERE tenant_id=$1 AND job_key=$2
            AND lease_token=$3 AND lease_until>clock_timestamp() FOR UPDATE",
    case epgsql:equery(Conn, Lock, Params) of
        {ok,_,[{1}]} -> ok;
        {ok,_,[]} -> throw(stale)
    end,
    Error = persist(Conn, Job, Result),
    Sql = "UPDATE gatewong.jobs SET lease_token=NULL,lease_until=NULL,last_error=$4,
        state=CASE WHEN $4::text IS NULL THEN 'done' WHEN attempts>=3 THEN 'failed' ELSE 'queued' END,
        finished_at=CASE WHEN $4 IS NULL OR attempts>=3 THEN now() END,
        run_at=CASE WHEN $4 IS NOT NULL AND attempts<3 THEN now()+interval '10 seconds'*attempts ELSE run_at END
        WHERE tenant_id=$1 AND job_key=$2 AND lease_token=$3 AND lease_until>clock_timestamp() RETURNING state",
    case epgsql:equery(Conn, Sql, Params ++ [Error]) of
        {ok,1,_,[{Status}]} -> Status;
        {ok,0,_,[]} -> throw(stale)
    end.

persist(Conn, #{tenant:=Tenant}, repair) ->
    gw_recovery:scan(Conn,Tenant),
    null;
persist(Conn, #{tenant:=Tenant,day:=Day}, {daily, Summary}) ->
    {ok,_} = epgsql:equery(Conn, "INSERT INTO gatewong.daily_reports(tenant_id,report_day,summary)
        VALUES ($1,$2,$3::text::jsonb) ON CONFLICT(tenant_id,report_day) DO UPDATE
        SET summary=excluded.summary,generated_at=now()
        WHERE gatewong.daily_reports.summary IS DISTINCT FROM excluded.summary", [Tenant,Day,Summary]),
    null;
persist(Conn, #{id:=Id,version:=Version}, {probe, Generation, Error}) ->
    Sql = "UPDATE gatewong.channels SET tested_at=now(),probe_error=$4,
        probe_until=CASE WHEN $4::text IS NOT NULL THEN now()+interval '30 seconds' END
        WHERE id=$1 AND config_version=$2 AND probe_generation=$3 AND status='active' AND verified_version=$2",
    case epgsql:equery(Conn, Sql, [Id,Version,Generation,Error]) of
        {ok,1} ->
            {ok,_,_} = epgsql:equery(Conn, "SELECT pg_notify('gatewong_snapshot','')", []),
            Error;
        {ok,0} -> null
    end;
persist(_, _, skipped) -> null;
persist(_, _, {error, Reason}) -> Reason.
