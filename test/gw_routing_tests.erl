-module(gw_routing_tests).
-include_lib("eunit/include/eunit.hrl").

weighted_test() ->
    rand:seed(exsss, {42, 43, 44}),
    A = #{<<"priority">> => 0, <<"weight">> => 7},
    B = A#{<<"weight">> => 3},
    C = A#{<<"priority">> => 1},
    Orders = [gw_selector:order([C,B,A]) || _ <- lists:seq(1, 10000)],
    Hits = length([1 || [First,Second,Last] <- Orders, First =:= A, Second =:= B, Last =:= C]),
    ?assert(Hits > 6700 andalso Hits < 7300),
    ?assertEqual(10000 - Hits, length([1 || Order <- Orders, Order =:= [B,A,C]])).

breaker_test() ->
    {ok, Pid} = gw_breaker:start_link(),
    C = #{<<"channel_id">> => a, <<"channel_model_id">> => m, <<"config_version">> => 1},
    try
        lists:foreach(fun(N) ->
            {ok, Ticket} = gw_breaker:acquire(C),
            gw_breaker:report(Ticket, case N rem 2 of 0 -> failure; 1 -> success end)
        end, lists:seq(1,10)),
        ?assertEqual(blocked, gw_breaker:acquire(C)),
        ?assertEqual(blocked, gw_breaker:acquire(C#{<<"channel_model_id">> => other})),
        B = C#{<<"channel_id">> => b, <<"channel_model_id">> => n},
        {ok, T} = gw_breaker:acquire(B),
        gw_breaker:report(T, {cooldown, 1}),
        timer:sleep(5),
        {ok, Probe} = gw_breaker:acquire(B),
        ?assertEqual(blocked, gw_breaker:acquire(B)),
        gw_breaker:report(Probe, success),
        ?assert(gw_breaker:available(B))
    after gen_server:stop(Pid) end.
