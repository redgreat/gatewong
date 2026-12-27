%%%-------------------------------------------------------------------
%%% @author wangcw
%%% @copyright (C) 2024, REDGREAT
%%% @doc
%%%
%%% gw_snapshot 的 eunit 用例：无主进程时不可用，快照到期后同样不可用。
%%%
%%% @end
%%% Created : 2026-12-27 15:28:21
%%%-------------------------------------------------------------------
-module(gw_snapshot_tests).
-author("wangcw").

-include_lib("eunit/include/eunit.hrl").

%%====================================================================
%% 测试用例
%%====================================================================

%% @doc
%% 没有快照进程也没有 ETS 表时，current/0 必须返回 unavailable 而不是崩溃。
%% @end
snapshot_without_owner_test() ->
    ?assertEqual(unavailable, gw_snapshot:current()).

%% @doc
%% 手工建表写入带有效期的快照，验证未过期时能读出 {ok, 版本, 配置}，过期后返回 unavailable。
%% @end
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
