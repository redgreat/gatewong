%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% PostgreSQL LISTEN 监听器：收到配置变更通知就唤醒快照进程重新加载。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_snapshot_listener).
-author("wangcw").

%%%===================================================================
%%% 行为
%%%===================================================================
-behaviour(gen_server).

%%%===================================================================
%%% 导出
%%%===================================================================
-export([start_link/0]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).

%%====================================================================
%% API 函数
%%====================================================================

%% @doc
%% 启动监听进程。进程未注册名字，由监督树按子进程规范持有。
%% @end
start_link() ->
    gen_server:start_link(?MODULE, [], []).

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 打开 exit 捕获，并给自己发一条 connect 开始建立数据库监听连接。
%% @end
init([]) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, undefined}.

%% @doc
%% 监听循环的消息分发，四个子句分别处理：
%%   connect —— 建立专用连接并执行 LISTEN gatewong_snapshot，成功后唤醒快照进程；
%%   notification —— 收到通道通知，唤醒快照进程重新加载配置；
%%   EXIT —— 连接意外断开，丢弃旧连接并安排重连；
%%   其它 —— 一律忽略，保持当前连接。
%% 失败或断开都走 reconnect/0 重试。
%% @end
handle_info(connect, undefined) ->
    case gw_db:connect([{async, self()}, {application_name, "gatewong_listener"}]) of
        {ok, Conn} ->
            case epgsql:squery(Conn, "LISTEN gatewong_snapshot") of
                {ok, [], []} ->
                    gw_snapshot:wake(),
                    {noreply, Conn};
                _ ->
                    epgsql:close(Conn),
                    reconnect()
            end;
        unavailable ->
            reconnect()
    end;
handle_info({epgsql, Conn, {notification, <<"gatewong_snapshot">>, _, _}}, Conn) ->
    gw_snapshot:wake(),
    {noreply, Conn};
handle_info({'EXIT', Conn, _Reason}, Conn) ->
    reconnect();
handle_info(_, Conn) ->
    {noreply, Conn}.

%%====================================================================
%% 内部函数
%%====================================================================

%% @doc
%% 清空连接状态并在 2 秒后重发 connect，返回 {noreply, undefined}。
%% @end
reconnect() ->
    erlang:send_after(2000, self(), connect),
    {noreply, undefined}.

%%====================================================================
%% gen_server 回调
%%====================================================================

%% @doc
%% 本模块不对外提供同步调用，一律回 {error, unsupported}。
%% @end
handle_call(_, _From, State) ->
    {reply, {error, unsupported}, State}.

%% @doc
%% 本模块不处理异步消息，原样保留状态。
%% @end
handle_cast(_, State) ->
    {noreply, State}.
