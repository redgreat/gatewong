-module(gw_selector).
-export([order/1]).

order(Candidates) ->
    Groups = lists:foldl(fun(#{<<"priority">> := P} = C, Acc) ->
        Acc#{P => [C | maps:get(P, Acc, [])]}
    end, #{}, Candidates),
    lists:append([weighted(maps:get(P, Groups)) || P <- lists:sort(maps:keys(Groups))]).

weighted([]) -> [];
weighted(Pool) ->
    Total = lists:sum([W || #{<<"weight">> := W} <- Pool]),
    Pick = choose(rand:uniform(Total), Pool),
    [Pick | weighted(lists:delete(Pick, Pool))].

choose(N, [#{<<"weight">> := W} = C | Rest]) ->
    case N =< W of
        true -> C;
        false -> choose(N - W, Rest)
    end.
