%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 数据库访问层：连接池取连接、执行查询与事务，并读取整份配置快照。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_db).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gen_server).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([
    children/0, start_link/1, snapshot/0, query/2, query/3, transaction/1, transaction/2, connect/1
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc 各池独立限额，不溢出到其它业务池。连接延迟到首次使用时建立。
children() ->
    Sizes = application:get_env(gatewong, db_pool_sizes, #{}),
    [
        child(Role, maps:get(Role, Sizes, Default))
     || {Role, Default} <- [{online, 6}, {settlement, 2}, {admin, 2}, {jobs, 2}, {snapshot, 1}]
    ].

child(Role, Size) when is_integer(Size), Size > 0 ->
    Pool = pool(Role),
    poolboy:child_spec(
        Pool,
        [
            {name, {local, Pool}},
            {worker_module, gw_db},
            {size, Size},
            {max_overflow, 0}
        ],
        [{role, Role}]
    );
child(Role, Size) ->
    error({invalid_pool_size, Role, Size}).

pool(online) -> gw_db_pool;
pool(settlement) -> gw_settlement_pool;
pool(admin) -> gw_admin_pool;
pool(jobs) -> gw_jobs_pool;
pool(snapshot) -> gw_snapshot_pool.

%% @doc
%% 启动一个池 worker 进程。poolboy 通过 worker_module 逐个拉起本模块实例。
%% @end
start_link(Args) ->
    gen_server:start_link(?MODULE, Args, []).

%% @doc
%% 读取整份配置快照，返回 {ok, 版本号, 配置映射, 冷却映射}、busy 或 unavailable。
%% 冷却映射记录各渠道当前生效的配置版本。
%% @end
snapshot() ->
    case
        run(
            snapshot,
            {simple,
                "SELECT version, config,\n"
                "          (SELECT coalesce(json_object_agg(id,config_version),'{}'::json) FROM gatewong.channels\n"
                "           WHERE status='active' AND probe_until>now()) FROM gatewong.snapshot WHERE singleton"}
        )
    of
        busy ->
            busy;
        {ok, _, [{Version, Config, Cooling}]} ->
            {ok, binary_to_integer(Version), json:decode(Config), json:decode(Cooling)};
        _ ->
            unavailable
    end.

%% @doc
%% 执行参数化查询，返回 epgsql 的原始结果或 unavailable。
%% @end
query(Sql, Params) ->
    query(online, Sql, Params).

query(Role, Sql, Params) ->
    run(Role, {extended, Sql, Params}).

%% @doc
%% 在事务里执行 Fun，Fun 接收连接句柄；事务提交失败或异常时返回 unavailable。
%% @end
transaction(Fun) ->
    transaction(online, Fun).

transaction(Role, Fun) ->
    run(Role, {transaction, Fun}).

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 在线准入允许短暂排队，已发往上游的结算有单独的等待窗口。
%% 快照池繁忙不同于数据库不可用；其它调用保持原有 unavailable 契约。
%% @end
run(Role, Query) ->
    Pool = pool(Role),
    {Block, Wait} =
        case Role of
            online -> {true, 200};
            settlement -> {true, 750};
            _ -> {false, 200}
        end,
    try poolboy:checkout(Pool, Block, Wait) of
        full when Role =:= snapshot -> busy;
        full ->
            unavailable;
        Worker ->
            try gen_server:call(Worker, Query, 3000) of
                Result ->
                    poolboy:checkin(Pool, Worker),
                    Result
            catch
                exit:_ ->
                    exit(Worker, kill),
                    unavailable
            end
    catch
        exit:_ -> unavailable
    end.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 初始化 worker，打开 exit 捕获以便感知连接进程退出。
%% @end
init(Args) ->
    process_flag(trap_exit, true),
    Role = proplists:get_value(role, Args, online),
    {ok, {Role, undefined}}.

%% @doc
%% 执行一次查询：连接已断则先重连，连接不可用时直接回 unavailable。
%% @end
handle_call(Query, _From, {Role, Connection}) ->
    case ensure_connection(Role, Connection) of
        {ok, Conn} ->
            %% 连接中断时提交结果可能未知，仅由上层按幂等键决定是否重试。
            try execute(Query, Conn) of
                {error, closed} -> disconnected(Role, Conn);
                Result -> {reply, Result, {Role, Conn}}
            catch
                exit:_ -> disconnected(Role, Conn)
            end;
        unavailable ->
            {reply, unavailable, {Role, undefined}}
    end.

disconnected(Role, Conn) ->
    catch epgsql:close(Conn),
    {reply, unavailable, {Role, undefined}}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 按查询类型分发到 epgsql：简单查询、参数化查询或事务。
%% @end
execute({simple, Sql}, Conn) ->
    epgsql:squery(Conn, Sql);
execute({extended, Sql, Params}, Conn) ->
    epgsql:equery(Conn, Sql, Params);
execute({transaction, Fun}, Conn) ->
    epgsql:with_transaction(Conn, Fun, [{reraise, false}, {ensure_committed, true}]).

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 本模块不处理异步消息，原样保留状态。
%% @end
handle_cast(_Message, State) ->
    {noreply, State}.

%% @doc
%% 连接进程退出时清空句柄，下次查询会重新连接；其它消息忽略。
%% @end
handle_info({'EXIT', Connection, _Reason}, {Role, Connection}) ->
    {noreply, {Role, undefined}};
handle_info(_Message, State) ->
    {noreply, State}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 检测已退出但 EXIT 尚未处理的连接，重连时标明业务池，便于从 pg_stat_activity 定位。
%% @end
ensure_connection(Role, Connection) ->
    case is_pid(Connection) andalso is_process_alive(Connection) of
        true ->
            {ok, Connection};
        false ->
            try
                connect([{application_name, "gatewong_" ++ atom_to_list(Role)}])
            catch
                exit:_ -> unavailable
            end
    end.

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 建立独立连接供 LISTEN 等长连接场景使用。
%% ExtraOptions 会追加到基础连接参数上，例如 {async, Pid} 用于接收通知。
%% @end
connect(ExtraOptions) ->
    case connection_options() of
        {ok, Host, Options} ->
            {ok, Conn} = epgsql_sock:start_link(),
            case
                epgsql:connect(
                    Conn,
                    Host,
                    os:getenv("PGUSER", "gatewong"),
                    os:getenv("PGPASSWORD", ""),
                    Options ++ ExtraOptions
                )
            of
                {ok, Conn} ->
                    {ok, Conn};
                {error, _} ->
                    epgsql:close(Conn),
                    unavailable
            end;
        unavailable ->
            unavailable
    end.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 从环境变量拼出连接参数。主机、端口、TLS 任一不合法都返回 unavailable。
%% @end
connection_options() ->
    case
        {
            os:getenv("PGHOST"),
            string:to_integer(os:getenv("PGPORT", "5432")),
            tls_options(os:getenv("PGHOST"))
        }
    of
        {Host, {Port, ""}, {ok, TLS}} when is_list(Host), Port > 0, Port =< 65535 ->
            {Address, ConnectPort} = address(Host, Port),
            {ok, Address, [
                {port, ConnectPort},
                {database, os:getenv("PGDATABASE", "gatewong")},
                {timeout, 1500},
                {codecs, []}
                | TLS
            ]};
        _ ->
            unavailable
    end.

%% @doc
%% 主机以斜杠开头时按 Unix 域套接字目录处理，端口置 0；否则按 TCP 主机与端口处理。
%% @end
address([$/ | _] = Directory, Port) ->
    Socket = filename:join(Directory, ".s.PGSQL." ++ integer_to_list(Port)),
    {{local, Socket}, 0};
address(Host, Port) ->
    {Host, Port}.

%% @doc
%% 按 PGSSLMODE 决定 TLS 参数。
%% 两个子句分别处理：verify-full 且提供了 CA 文件时强制校验对端证书，
%% disable 时关闭 TLS；其余组合视为配置非法。
%% @end
tls_options(Host) ->
    case {os:getenv("PGSSLMODE", "verify-full"), os:getenv("PGSSLROOTCERT")} of
        {"verify-full", CA} when is_list(Host), Host =/= "", is_list(CA), CA =/= "" ->
            {ok, [
                {ssl, required},
                {ssl_opts, [
                    {verify, verify_peer},
                    {server_name_indication, Host},
                    {cacertfile, CA}
                ]}
            ]};
        {"disable", _} ->
            {ok, [{ssl, false}]};
        _ ->
            unavailable
    end.
