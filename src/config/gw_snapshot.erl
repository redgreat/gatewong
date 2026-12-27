-module(gw_snapshot).
-behaviour(gen_server).
-export([start_link/0, current/0, wake/0, cooling/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

wake() ->
    gen_server:cast(?MODULE, refresh).

cooling(Id, Version) ->
    try ets:lookup(?MODULE, cooling) of
        [{cooling, #{Id := Version}}] -> true;
        _ -> false
    catch error:badarg -> false end.

current() ->
    try ets:lookup(?MODULE, current) of
        [{current, Version, Config, ExpiresAt}] ->
            case erlang:monotonic_time(millisecond) < ExpiresAt of
                true -> {ok, Version, Config};
                false -> unavailable
            end;
        [] -> unavailable
    catch
        error:badarg -> unavailable
    end.

init([]) ->
    ets:new(?MODULE, [named_table, protected, {read_concurrency, true}]),
    self() ! refresh,
    {ok, undefined}.

handle_info(refresh, State) ->
    refresh(),
    erlang:send_after(1000, self(), refresh),
    {noreply, State}.

refresh() ->
    case gw_db:snapshot() of
        {ok, Version, Config, Cooling} ->
            ExpiresAt = erlang:monotonic_time(millisecond) + 5000,
            ets:insert(?MODULE, [{current, Version, Config, ExpiresAt}, {cooling, Cooling}]);
        unavailable ->
            ets:delete(?MODULE, current)
    end.

handle_call(_Request, _From, State) ->
    {reply, {error, unsupported}, State}.

handle_cast(refresh, State) ->
    refresh(),
    {noreply, State}.
