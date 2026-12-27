-module(gw_limiter).
-behaviour(gen_server).
-export([children/0, start_link/1, acquire/3, resize/3, release/2, tokens/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(SHARDS, {gw_limit_0, gw_limit_1, gw_limit_2, gw_limit_3}).

children() ->
    [#{id => Name, start => {?MODULE, start_link, [Name]}} || Name <- tuple_to_list(?SHARDS)].

start_link(Name) -> gen_server:start_link({local, Name}, ?MODULE, [], []).

acquire(Key, Limits, Estimate) ->
    Shard = element(1 + erlang:phash2(Key, tuple_size(?SHARDS)), ?SHARDS),
    gen_server:call(Shard, {acquire, Key, Limits, Estimate}).

resize({Shard, Ref}, TPM, Estimate) ->
    gen_server:call(Shard, {resize, Ref, TPM, Estimate}).

release({Shard, Ref}, Actual) -> gen_server:call(Shard, {release, Ref, Actual}).

tokens(#{<<"prompt_tokens">> := Input, <<"completion_tokens">> := Output}) -> Input + Output;
tokens(#{<<"total_tokens">> := Total}) -> Total;
tokens(_) -> unknown.

init([]) ->
    erlang:send_after(60000, self(), prune),
    {ok, ets:new(?MODULE, [private])}.

handle_call({acquire, Key, {RPM, TPM, Max}, Estimate}, {Owner, _}, Tab) ->
    Now = erlang:monotonic_time(millisecond),
    {Starts, Usage, Leases} = current(Tab, Key, Now),
    Used = lists:sum([N || {_, N} <- Usage]) + lists:sum(maps:values(Leases)),
    case check(RPM, TPM, Max, length(Starts), Used + Estimate, map_size(Leases)) of
        ok ->
            Ref = monitor(process, Owner),
            ets:insert(Tab, [{Key, [{Now, Ref} | Starts], Usage, Leases#{Ref => Estimate}}, {Ref, Key}]),
            {reply, {ok, {self(), Ref}}, Tab};
        Error -> {reply, Error, Tab}
    end;
handle_call({resize, Ref, TPM, Estimate}, _, Tab) ->
    case ets:lookup(Tab, Ref) of
        [] -> {reply, expired, Tab};
        [{Ref, Key}] ->
            {Starts, Usage, Leases} = current(Tab, Key, erlang:monotonic_time(millisecond)),
            Updated = Leases#{Ref := Estimate},
            Total = lists:sum([N || {_, N} <- Usage]) + lists:sum(maps:values(Updated)),
            case check(0, TPM, 0, 0, Total, 0) of
                ok ->
                    ets:insert(Tab, {Key, Starts, Usage, Updated}),
                    {reply, ok, Tab};
                Error -> {reply, Error, Tab}
            end
    end;
handle_call({release, Ref, Actual}, _, Tab) ->
    finish(Tab, Ref, Actual),
    {reply, ok, Tab}.

check(RPM, _, _, Count, _, _) when RPM > 0, Count >= RPM -> rpm;
check(_, TPM, _, _, Total, _) when TPM > 0, Total > TPM -> tpm;
check(_, _, Max, _, _, Active) when Max > 0, Active >= Max -> concurrency;
check(_, _, _, _, _, _) -> ok.

%% Request starts expire independently of token holds on long-running streams.
current(Tab, Key, Now) ->
    case ets:lookup(Tab, Key) of
        [] -> {[], [], #{}};
        [{_, Starts, Usage, Leases}] ->
            Recent = fun({Time, _}) -> Time > Now - 60000 end,
            {lists:takewhile(Recent, Starts), lists:takewhile(Recent, Usage), Leases}
    end.

finish(Tab, Ref, Actual) ->
    case ets:take(Tab, Ref) of
        [] -> ok;
        [{Ref, Key}] ->
            demonitor(Ref, [flush]),
            Now = erlang:monotonic_time(millisecond),
            {Starts, Usage, Leases} = current(Tab, Key, Now),
            {Estimate, Remaining} = maps:take(Ref, Leases),
            {NewStarts, NewUsage} = case Actual of
                cancel -> {lists:keydelete(Ref, 2, Starts), Usage};
                unknown -> {Starts, [{Now, Estimate} | Usage]};
                N -> {Starts, [{Now, N} | Usage]}
            end,
            ets:insert(Tab, {Key, NewStarts, NewUsage, Remaining})
    end.

handle_info({'DOWN', Ref, process, _, _}, Tab) ->
    finish(Tab, Ref, unknown),
    {noreply, Tab};
handle_info(prune, Tab) ->
    Now = erlang:monotonic_time(millisecond),
    lists:foreach(fun({Key, _, _, _}) ->
        case current(Tab, Key, Now) of
            {[], [], Leases} when map_size(Leases) =:= 0 -> ets:delete(Tab, Key);
            _ -> ok
        end
    end, ets:match_object(Tab, {'_', '_', '_', '_'})),
    erlang:send_after(60000, self(), prune),
    {noreply, Tab}.

handle_cast(_, Tab) -> {noreply, Tab}.
