-module(gw_breaker).
-behaviour(gen_server).
-export([start_link/0, acquire/1, report/2, available/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
init([]) ->
    erlang:send_after(60000, self(), prune),
    {ok, #{}}.

keys(#{<<"channel_id">> := Channel, <<"channel_model_id">> := Model,
       <<"config_version">> := Version}) ->
    [{channel, Channel, Version}, {model, Model, Version}].

available(C) -> gen_server:call(?MODULE, {available, keys(C)}).
acquire(C) -> gen_server:call(?MODULE, {acquire, keys(C)}).
report(Ticket, Result) -> gen_server:call(?MODULE, {report, Ticket, Result}).

handle_call({available, Keys}, _, State) ->
    {reply, allowed(Keys, State, now_ms()), State};
handle_call({acquire, Keys}, {Pid, _}, State) ->
    Now = now_ms(),
    case allowed(Keys, State, Now) of
        false -> {reply, blocked, State};
        true ->
            Probes = [K || K <- Keys, is_integer(maps:get(K, State, []))],
            Ref = case Probes of [] -> undefined; _ -> monitor(process, Pid) end,
            Reserved = lists:foldl(fun(K, S) -> S#{K => Ref} end, State, Probes),
            {reply, {ok, {Keys, Ref}}, Reserved}
    end;
handle_call({report, {Keys, Ref}, Result}, _, State) ->
    case Ref of undefined -> ok; _ -> demonitor(Ref, [flush]) end,
    Now = now_ms(),
    Next = lists:foldl(fun(K, S) ->
        S#{K => update(maps:get(K, S, []), Ref, Result, Now)}
    end, State, Keys),
    {reply, ok, Next}.

handle_info(prune, State) ->
    Cutoff = now_ms() - 60000,
    Live = maps:filter(fun
        (_, []) -> false;
        (_, [{Last, _, _} | _]) -> Last > Cutoff;
        (_, _) -> true
    end, State),
    erlang:send_after(60000, self(), prune),
    {noreply, Live};
handle_info({'DOWN', Ref, process, _, _}, State) ->
    {noreply, maps:map(fun(_, V) when V =:= Ref -> now_ms(); (_, V) -> V end, State)};
handle_info(_, State) -> {noreply, State}.
handle_cast(_, State) -> {noreply, State}.

now_ms() -> erlang:monotonic_time(millisecond).

allowed([{channel, Id, Version}|_] = Keys, State, Now) ->
    not gw_snapshot:cooling(Id, Version) andalso lists:all(fun(K) ->
        V = maps:get(K, State, []),
        is_list(V) orelse (is_integer(V) andalso V =< Now)
    end, Keys).

%% A late result from a closed generation must not release another request's probe.
update(V, Ref, _, _) when is_reference(V), V =/= Ref -> V;
update(V, _, {cooldown, Ms}, Now) when is_integer(V) -> max(V, Now + Ms);
update(V, _, _, _) when is_integer(V) -> V;
update(_, _, {cooldown, Ms}, Now) -> Now + Ms;
update(Ref, Ref, failure, Now) -> Now + 30000;
update(Ref, Ref, neutral, Now) -> Now;
update(Ref, Ref, success, _) -> [];
update(History, _, neutral, _) -> History;
update(History, _, Result, Now) ->
    % Keep at most one bucket per second for each channel and model.
    Second = Now - ((Now rem 1000 + 1000) rem 1000),
    Failed = case Result of failure -> 1; success -> 0 end,
    Recent = case History of
        [{Second, N, F} | Rest] -> [{Second, N+1, F+Failed} | Rest];
        _ -> [{Second, 1, Failed} | lists:takewhile(fun({T, _, _}) -> T > Second - 60000 end, History)]
    end,
    {Count, Failures} = lists:foldl(fun({_, Total, Errors}, {C, E}) ->
        {C + Total, E + Errors}
    end, {0, 0}, Recent),
    case Count >= 10 andalso 2 * Failures >= Count of
        true -> Now + 30000;
        false -> Recent
    end.
