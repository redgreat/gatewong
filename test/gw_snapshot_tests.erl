-module(gw_snapshot_tests).
-include_lib("eunit/include/eunit.hrl").

snapshot_without_owner_test() ->
    ?assertEqual(unavailable, gw_snapshot:current()).

snapshot_expiry_test() ->
    Table = ets:new(gw_snapshot, [named_table]),
    try
        Now = erlang:monotonic_time(millisecond),
        Config = #{<<"aliases">> => []},
        ets:insert(Table, {current, 1, Config, Now + 5000}),
        ?assertEqual({ok, 1, Config}, gw_snapshot:current()),
        ets:insert(Table, {current, 1, Config, Now}),
        ?assertEqual(unavailable, gw_snapshot:current())
    after
        ets:delete(Table)
    end.
