-module(gw_snapshot_listener).
-behaviour(gen_server).
-export([start_link/0]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).

start_link() ->
    gen_server:start_link(?MODULE, [], []).

init([]) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, undefined}.

handle_info(connect, undefined) ->
    case gw_db:connect([{async, self()}]) of
        {ok, Conn} ->
            case epgsql:squery(Conn, "LISTEN gatewong_snapshot") of
                {ok, [], []} ->
                    gw_snapshot:wake(),
                    {noreply, Conn};
                _ ->
                    epgsql:close(Conn),
                    reconnect()
            end;
        unavailable -> reconnect()
    end;
handle_info({epgsql, Conn, {notification, <<"gatewong_snapshot">>, _, _}}, Conn) ->
    gw_snapshot:wake(),
    {noreply, Conn};
handle_info({'EXIT', Conn, _Reason}, Conn) ->
    reconnect();
handle_info(_, Conn) ->
    {noreply, Conn}.

reconnect() ->
    erlang:send_after(2000, self(), connect),
    {noreply, undefined}.

handle_call(_, _From, State) ->
    {reply, {error, unsupported}, State}.

handle_cast(_, State) ->
    {noreply, State}.
