-module(gw_limiter_tests).
-include_lib("eunit/include/eunit.hrl").

lease_test() ->
    Key = <<"lease-test">>,
    Shard = lists:nth(erlang:phash2(Key, 4)+1, gw_limiter:children()),
    {ok, Pid} = gw_limiter:start_link(maps:get(id, Shard)),
    try
        Parent = self(),
        Owner = spawn(fun() ->
            {ok, Lease} = gw_limiter:acquire(Key, {0,0,1}, 10),
            Parent ! {ready, Lease},
            receive stop -> ok end
        end),
        receive {ready, _} -> ok after 1000 -> error(no_lease) end,
        ?assertEqual(concurrency, gw_limiter:acquire(Key, {0,0,1}, 1)),
        Owner ! stop,
        {ok, Next} = wait_free(Key, 50),
        ok = gw_limiter:release(Next, 5),
        ok = gw_limiter:release(Next, 5),
        ?assertEqual(tpm, gw_limiter:acquire(Key, {0,15,1}, 1)),
        {ok, Last} = gw_limiter:acquire(Key, {0,16,1}, 1),
        gw_limiter:release(Last, cancel),
        ?assertMatch({ok,_}, gw_limiter:acquire(Key, {3,16,1}, 1))
    after gen_server:stop(Pid) end.

wait_free(_, 0) -> error(lease_not_released);
wait_free(Key, N) ->
    case gw_limiter:acquire(Key, {0,0,1}, 10) of
        concurrency -> timer:sleep(5), wait_free(Key, N-1);
        Result -> Result
    end.
