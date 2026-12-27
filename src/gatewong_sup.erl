%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% gatewong 顶层监督者，拉起数据库连接池、配置快照、限流、熔断与后台任务等常驻进程。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gatewong_sup).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(supervisor).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([start_link/0, init/1]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 启动顶层监督者，以 {local, ?MODULE} 注册进程名。
%% @end
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% @doc
%% 监督者初始化回调，返回 one_for_one 策略下的全部子进程规范。
%% 子进程按依赖顺序排列：数据库连接池与配置快照在前，HTTP 监听在最后。
%% @end
init([]) ->
    Pool = poolboy:child_spec(gw_db_pool, [
        {name, {local, gw_db_pool}},
        {worker_module, gw_db},
        {size, 4},
        {max_overflow, 0}
    ]),
    Snapshot = #{id => gw_snapshot, start => {gw_snapshot, start_link, []}},
    Listener = #{id => gw_snapshot_listener, start => {gw_snapshot_listener, start_link, []}},
    Breaker = #{id => gw_breaker, start => {gw_breaker, start_link, []}},
    Jobs = #{id => gw_jobs, start => {gw_jobs, start_link, []}},
    {ok, {
        #{strategy => one_for_one},
        [Pool, Snapshot, Listener] ++ gw_limiter:children() ++ [Breaker, Jobs, gw_http:child_spec()]
    }}.
