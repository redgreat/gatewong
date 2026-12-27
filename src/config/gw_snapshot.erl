%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% 配置快照的 ETS 缓存：后台定时从库里取快照，请求路径只读 ETS、不查库。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_snapshot).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gen_server).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([start_link/0, current/0, wake/0, cooling/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 启动快照进程，并以 {local, ?MODULE} 注册进程名。
%% @end
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc
%% 异步通知快照进程立即刷新，不等待结果。
%% @end
wake() ->
    gen_server:cast(?MODULE, refresh).

%% @doc
%% 判断 Id 对应的配置版本是否正处于冷却期（刚刚失效、暂不可重新启用）。
%% 表不存在时返回 false。
%% @end
cooling(Id, Version) ->
    try ets:lookup(?MODULE, cooling) of
        [{cooling, #{Id := Version}}] -> true;
        _ -> false
    catch
        error:badarg -> false
    end.

%% @doc
%% 读取当前配置快照，返回 {ok, 版本号, 配置映射} 或 unavailable。
%% 快照带 5 秒有效期，过期即视为不可用，避免请求读到陈旧配置。
%% 表尚未建好时同样返回 unavailable。
%% @end
current() ->
    try ets:lookup(?MODULE, current) of
        [{current, Version, Config, ExpiresAt}] ->
            case erlang:monotonic_time(millisecond) < ExpiresAt of
                true -> {ok, Version, Config};
                false -> unavailable
            end;
        [] ->
            unavailable
    catch
        error:badarg -> unavailable
    end.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 建好 protected 且支持并发读的 ETS 表，然后给自己发一条 refresh 立即加载首份快照。
%% @end
init([]) ->
    ets:new(?MODULE, [named_table, protected, {read_concurrency, true}]),
    self() ! refresh,
    {ok, undefined}.

%% @doc
%% 每 1 秒刷新一次快照，刷新后重新排下一次定时器。
%% @end
handle_info(refresh, State) ->
    refresh(),
    erlang:send_after(1000, self(), refresh),
    {noreply, State}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 从库里取最新快照写入 ETS，同时记录有效期；池忙时不延长旧快照有效期，确认数据库故障时立即失效。
%% @end
refresh() ->
    case gw_db:snapshot() of
        {ok, Version, Config, Cooling} ->
            ExpiresAt = erlang:monotonic_time(millisecond) + 5000,
            ets:insert(?MODULE, [{current, Version, Config, ExpiresAt}, {cooling, Cooling}]);
        busy ->
            ok;
        unavailable ->
            ets:delete_all_objects(?MODULE)
    end.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 本模块不对外提供同步调用，一律回 {error, unsupported}。
%% @end
handle_call(_Request, _From, State) ->
    {reply, {error, unsupported}, State}.

%% @doc
%% 处理异步 refresh 通知，立即刷新快照。
%% @end
handle_cast(refresh, State) ->
    refresh(),
    {noreply, State}.
